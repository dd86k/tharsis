/// Pages to propose, review, merge, and close pull requests.
module tharsis.pull_pages;

import std.algorithm.searching : canFind;
import std.conv : ConvException, text, to;
import std.typecons : Nullable, nullable;
import ddhttpd;
import ddlogger;
import tharsis.accounts : Access, Account, AccountName, AccountStore;
import tharsis.discussion;
import tharsis.finder : RepositoryFinder;
import tharsis.git;
import tharsis.html : encodeUrl, Html;
import tharsis.limits : VisitorLimits;
import tharsis.locks : Hold, RepositoryLocks, Use;
import tharsis.parts;
import tharsis.protection : Protections;
import tharsis.pull_sync : PullSync;
import tharsis.pulls;
import tharsis.web;

/// Shown when a title is not acceptable.
private enum TITLE_RULE = "The title has to be a line of up to 200 characters.";
static assert(Title.LENGTH_MAX == 200);
/// Shown when a description or comment is not acceptable.
private enum REMARK_RULE = "This text is too long.";
/// Shown when an open pull request has the same branches.
private enum TWIN = "There already is an open pull request for these branches.";
/// Shown when there was a push since the page was opened.
private enum CHANGED = "It just changed, look at it again.";
/// Shown when it is too late to do something.
private enum NOT_OPEN = "It is not open anymore.";
/// Shown when a comment is for a line that nobody can comment on.
private enum NO_LINE = "The changes do not have this line.";

/// Branches someone wants to merge.
private struct Proposal
{
	Repository source;
	/// Branch having the changes, with an empty name when not chosen yet.
	Target from;
	/// Repository it is for, which can be the same.
	Repository target;
	Target into;

	/// True once both branches are chosen.
	bool isWhole() const { return from.name.length && into.name.length; }

	/// Repository to compare them in, with pages of the source.
	Repository both()
	{
		return source == target ? source : source.borrowing(target);
	}
}

/// What came out of trying to merge a pull request.
private struct Trial
{
	/// Why it cannot be merged, or null.
	string obstacle;
	/// Files with conflicts, as far as known.
	string[] conflicts;
	/// Tip of the branch to merge into.
	ObjectId into;
	/// Newest commit in common with that branch.
	ObjectId base;
	/// Files of the merge.
	ObjectId tree;
}

/// Serves the pull requests of repositories.
final class PullPages
{
	///
	this(PullStore pulls, AccountStore accounts, RepositoryFinder finder, RepositoryLocks locks, PullSync sync,
		Protections protections, VisitorLimits limits)
	{
		this.limits = limits;
		this.pulls = pulls;
		this.accounts = accounts;
		this.finder = finder;
		this.locks = locks;
		this.sync = sync;
		this.protections = protections;
	}

	/// Add the pull request routes to server.
	void addRoutes(HTTPServer server)
	{
		void add(string path, RequestHandler handler)
		{
			RequestHandler limited = limits.limit(handler);
			server.get(path, limited).head(path, limited);
		}
		void form(string path, RequestHandler handler)
		{
			server.post(path, formHandler(handler));
		}
		enum PULLS = "/repos/:owner/:repo/pulls";
		add(PULLS, &replyList);
		// NOTE: Before the numbers, as the first match counts
		add(PULLS ~ "/new", &replyNew);
		form(PULLS ~ "/new", &create);
		add(PULLS ~ "/:number", &replyPull);
		form(PULLS ~ "/:number/comment", &comment);
		form(PULLS ~ "/:number/approve", (ref HTTPRequest req) => review(req, true));
		form(PULLS ~ "/:number/reject", (ref HTTPRequest req) => review(req, false));
		form(PULLS ~ "/:number/merge", &merge);
		form(PULLS ~ "/:number/delete-branch", &deleteBranch);
		form(PULLS ~ "/:number/close", &close);
		form(PULLS ~ "/:number/reopen", &reopen);
		form(PULLS ~ "/:number/edit", &edit);
	}

private:
	PullStore pulls;
	AccountStore accounts;
	RepositoryFinder finder;
	RepositoryLocks locks;
	PullSync sync;
	Protections protections;
	VisitorLimits limits;

	/// Reply with the pull requests of a repository, by default the open ones.
	void replyList(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		bool open = req.query("state") != "closed";
		size_t page = pageNumber(req);
		// One more to know if there is a next page
		Pull[] found = pulls.list(repo.name, open, PAGE_SIZE + 1, (page - 1) * PAGE_SIZE);
		bool more = found.length > PAGE_SIZE;
		if (more)
			found = found[0 .. PAGE_SIZE];

		Html html = startPage(viewer, limits, repo, Tab.pulls, null);
		html.put(`<div class="panel"><div class="panel-title"><h1>Pull Requests</h1>`);
		if (canPush(viewer, repo))
			html.putf!`<a class="tools button" href="%s">New pull request</a>`(pageUrl(repo, "pulls/new"));
		html.put(`</div><p class="panel-body bar">`);
		string url = pageUrl(repo, "pulls");
		void filter(bool state, string query, string label)
		{
			string count = text(pulls.count(repo.name, state), " ", label);
			if (state == open)
				html.putf!`<b>%s</b> `(count);
			else
				html.putf!`<a href="%s">%s</a> `(url ~ query, count);
		}
		filter(true, null, "open");
		filter(false, "?state=closed", "closed");
		html.put(`</p>`);
		if (found.length)
			putPulls(html, found, false);
		else
			html.put(`<p class="panel-body">None here.</p>`);
		html.put(`</div>`);
		if (viewer.account.isNull == false && canPush(viewer, repo) == false)
			html.putf!(`<p class="muted">To propose changes, <a href="%s">fork this repository</a> `~
				`and push them there.</p>`)(pageUrl(repo, "fork"));
		html.put(`<p class="pager">`);
		url ~= open ? "?page=" : "?state=closed&page=";
		if (page > 1)
			html.putf!`<a class="button" href="%s%d">&laquo; Newer</a> `(url, page - 1);
		if (more)
			html.putf!`<a class="button" href="%s%d">Older &raquo;</a>`(url, page + 1);
		html.put(`</p></main>`);
		replyPage(req, viewer, repo.name ~ " pull requests", html);
	}

	/// Reply with the form for a pull request from the "from" branch of the repository
	/// into another, called like "alice/tools:main".
	void replyNew(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Proposal proposal = findProposal(req, viewer, req.query("from"), req.query("into"));
		putNew(req, viewer, proposal, null, null, null);
	}

	/// Create a pull request, or show the form again.
	void create(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Form form = Form.parse(req.payload);
		string from = form.get("from");
		string into = form.get("into");
		Proposal proposal = findProposal(req, viewer, from, into);
		if (proposal.isWhole == false)
			throw new HTTPServerException(HTTPStatus.badRequest, "Choose two branches");
		Nullable!Title title = Title.parse(form.get("title"));
		Nullable!Remark description = Remark.parse(form.get("description"));
		string error;
		Pull pull;
		if (title.isNull)
			error = TITLE_RULE;
		else if (description.isNull)
			error = REMARK_RULE;
		else
		{
			Hold hold = locks.take(Use.share, proposal.source.name, proposal.target.name);
			scope(exit) hold.release();
			// Everything could be different after waiting
			viewer = requireLogin(req, accounts);
			proposal = findProposal(req, viewer, from, into);
			pull.repository = proposal.target.name;
			pull.authorId = viewer.account.get.id;
			pull.title = title.get.toString();
			pull.description = description.get.toString();
			pull.source = proposal.source.name;
			pull.sourceBranch = proposal.from.name;
			pull.branch = proposal.into.name;
			error = pulls.hasTwin(pull) ? TWIN : add(pull, proposal);
		}
		if (error)
		{
			putNew(req, viewer, proposal, form.get("title"), form.get("description"), error);
			return;
		}
		// In case of a push since
		sync.request(pull.repository);
		logInfo("%s created pull request %d of %s from %s", viewer.account.get.name, pull.number,
			pull.repository, pull.source);
		req.redirect(HTTPStatus.seeOther, pullUrl(pull));
	}

	/// Copy what proposal has into its target, and add it as pull, which gets its
	/// number. Text of the error, or null.
	string add(ref Pull pull, Proposal proposal)
	{
		Repository both = proposal.both;
		// Before anything is copied
		if (both.mergeBase(proposal.from.commit, proposal.into.commit).isNull ||
			both.divergence(proposal.from.commit, proposal.into.commit).ahead == 0)
			return "There is nothing to merge.";
		pull.number = pulls.reserve(pull.repository);
		pull.head = proposal.target.fetchPull(proposal.source, pull.sourceBranch, pull.number);
		Nullable!ObjectId base = proposal.target.mergeBase(pull.head, proposal.into.commit);
		if (base.isNull)
			return "The branch just changed, try again.";
		pull.base = base.get;
		return pulls.add(pull) ? null : TWIN;
	}

	/// Reply with a pull request, with a form to comment on the line in the "on" argument.
	void replyPull(ref HTTPRequest req)
	{
		string on = req.query("on");
		Viewer viewer = on.length ? requireLogin(req, accounts) : identify(req, accounts);
		Repository repo;
		Pull pull = findPull(req, viewer, repo);
		Draft draft;
		if (on.length)
		{
			draft.spot = Spot.parse(on);
			if (draft.spot.isNull)
				draft.error = NO_LINE;
		}
		putPull(req, viewer, repo, pull, draft);
	}

	/// Add a comment, or show the pull request again.
	void comment(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Repository repo;
		Pull pull = findPull(req, viewer, repo);
		Form form = Form.parse(req.payload);
		Draft draft;
		draft.text = form.get("body");
		string on = form.get("on");
		string thread = form.get("thread");
		if (on.length)
			draft.spot = Spot.parse(on);
		else if (thread.length)
			try
				draft.thread = thread.to!long;
			catch (ConvException)
				throw new HTTPServerException(HTTPStatus.notFound, "Comment not found");

		Nullable!Remark remark = Remark.parse(draft.text);
		long author = viewer.account.get.id;
		long id;
		if (remark.isNull)
			draft.error = REMARK_RULE;
		else if (remark.get.isEmpty)
			draft.error = "Write something first.";
		else if (on.length)
			id = commentLine(repo, pull, author, remark.get, form.get("commit"), draft);
		else if (thread.length)
		{
			id = pulls.reply(pull.id, draft.thread, author, remark.get);
			if (id == 0)
				throw new HTTPServerException(HTTPStatus.notFound, "Comment not found");
		}
		else
			id = pulls.comment(pull.id, author, remark.get);
		if (draft.error)
		{
			putPull(req, viewer, repo, pull, draft);
			return;
		}
		logInfo("%s commented on pull request %d of %s", viewer.account.get.name, pull.number, repo.name);
		req.redirect(HTTPStatus.seeOther, text(pullUrl(pull), "#event-", id));
	}

	/// Comment on the line of draft, seen in a commit. Its ID, or 0 with an error in draft.
	long commentLine(ref const Repository repo, ref Pull pull, long author, Remark remark, string seen,
		ref Draft draft)
	{
		Diff diff = repo.diff(Span(nullable(pull.base), pull.head), DIFF_LIMIT);
		if (draft.spot.isNull == false && pull.commit(draft.spot.get.side).toString() != seen)
			draft.spot = followSpot(repo, diff, pull, seen, draft.spot.get);
		Nullable!Found found;
		if (draft.spot.isNull == false)
			found = findLine(diff, pull, draft.spot.get);
		long id;
		if (found.isNull == false)
			id = pulls.comment(pull, found.get.place, found.get.excerpt, author, remark);
		if (id)
			return id;
		// Not for the line that has its number now
		draft.spot.nullify();
		draft.error = "This line just changed. What you wrote is in the form below.";
		pull = pulls.find(pull.repository, pull.number).get(pull);
		return 0;
	}

	/// Add a review, or show the pull request again.
	void review(ref HTTPRequest req, bool approved)
	{
		Viewer viewer = requireLogin(req, accounts);
		Repository repo;
		Pull pull = findPull(req, viewer, repo);
		if (viewer.account.get.id == pull.authorId)
			throw new HTTPServerException(HTTPStatus.forbidden, "Not for its author");
		Form form = Form.parse(req.payload);
		Draft draft;
		draft.text = form.get("body");
		Nullable!Remark remark = Remark.parse(draft.text);
		long id;
		if (remark.isNull)
			draft.error = REMARK_RULE;
		else if (pull.state != PullState.open)
			draft.error = NOT_OPEN;
		else if (pull.head.toString() == form.get("head"))
			id = pulls.review(pull, viewer.account.get.id, approved, remark.get);
		if (id == 0)
		{
			if (draft.error is null)
				draft.error = CHANGED;
			putPull(req, viewer, repo, pull, draft);
			return;
		}
		logInfo("%s %s pull request %d of %s", viewer.account.get.name, approved ? "approved" : "rejected",
			pull.number, repo.name);
		req.redirect(HTTPStatus.seeOther, text(pullUrl(pull), "#event-", id));
	}

	/// Merge a pull request, or show it again.
	void merge(ref HTTPRequest req)
	{
		Repository repo;
		Pull pull;
		Viewer viewer = requirePush(req, repo, pull);
		Hold hold = locks.take(Use.edit, repo.name);
		scope(exit) hold.release();
		// Everything could be different after waiting
		viewer = requirePush(req, repo, pull);
		string error = tryMerging(viewer.account.get, repo, pull, Form.parse(req.payload).get("head"));
		if (error)
		{
			putPull(req, viewer, repo, pull, failed(error));
			return;
		}
		// Others can be from or to the same branch
		sync.request(repo.name);
		logInfo("%s merged pull request %d of %s", viewer.account.get.name, pull.number, repo.name);
		req.redirect(HTTPStatus.seeOther, pullUrl(pull));
	}

	/// Merge a pull request as account, who saw it with its last commit being seen. Text
	/// of the error, or null.
	string tryMerging(ref const Account account, ref const Repository repo, Pull pull, string seen)
	{
		if (pull.state != PullState.open)
			return NOT_OPEN;
		if (pull.head.toString() != seen)
			return CHANGED;
		Trial trial = tryOut(repo, pull);
		if (trial.obstacle)
			return trial.obstacle;
		if (repo.isCheckedOut(pull.branch))
			return "The branch is checked out on the server, so only git can merge there.";

		// Everyone who can read the target gets to see this
		string from = pull.sourceBranch;
		if (pull.source && pull.source != pull.repository && accounts.isPublic(pull.source))
			from = pull.source ~ ":" ~ from;
		string number = text("pull request #", pull.number);
		ObjectId commit = repo.commitMerge(trial.tree, trial.into, pull.head,
			text("Merge ", number, " from ", from), pull.title, account.name);
		// Not known anymore after, when the branch has all of head
		if (trial.base != pull.base)
		{
			pulls.move(pull, trial.base, pull.head);
			pull.base = trial.base;
			followLines(pulls, repo, pull);
		}
		bool merged = pulls.merge(pull, account.id, commit,
			() => repo.moveBranch(pull.branch, trial.into, commit, account.name, "merge " ~ number));
		return merged ? null : CHANGED;
	}

	/// Delete the branch that a merged pull request is from, or show it again.
	void deleteBranch(ref HTTPRequest req)
	{
		Repository repo;
		Viewer viewer = requireLogin(req, accounts);
		Pull pull = findPull(req, viewer, repo);
		string source = pull.source;
		if (source is null || accounts.access(viewer.account, source) < Access.write)
			throw new HTTPServerException(HTTPStatus.forbidden, "Only for those who can push there");
		Hold hold = locks.take(Use.edit, source);
		scope(exit) hold.release();
		// Everything could be different after waiting
		viewer = requireLogin(req, accounts);
		pull = findPull(req, viewer, repo);
		Nullable!Repository found = pull.source == source ? findLeftover(viewer, pull) : Nullable!Repository();
		if (found.isNull || found.get.deleteBranch(pull.sourceBranch, pull.head, viewer.account.get.name) == false)
		{
			putPull(req, viewer, repo, pull, failed("The branch changed, or is still needed."));
			return;
		}
		// The commit is all it takes to bring it back
		logInfo("%s deleted branch %s of %s, which was at %s", viewer.account.get.name, pull.sourceBranch, source,
			pull.head.toString());
		req.redirect(HTTPStatus.seeOther, pullUrl(pull));
	}

	/// Repository having the branch of a merged pull request, or null if viewer cannot delete it,
	/// or if something still needs it.
	Nullable!Repository findLeftover(ref const Viewer viewer, ref const Pull pull)
	{
		Nullable!Repository none;
		if (pull.state != PullState.merged || pull.source is null ||
			accounts.access(viewer.account, pull.source) < Access.write)
			return none;
		Nullable!Repository source = finder.byName(pull.source);
		if (source.isNull)
			return none;
		string branch = pull.sourceBranch;
		Nullable!ObjectId tip = source.get.branch(branch);
		if (tip.isNull || tip.get != pull.head || source.get.currentBranch() == branch ||
			source.get.isCheckedOut(branch) || protections.list(source.get).canFind(branch))
			return none;
		foreach (ref Pull open; pulls.affectedBy(pull.source))
			if ((open.source == pull.source && open.sourceBranch == branch) ||
				(open.repository == pull.source && open.branch == branch))
				return none;
		return source;
	}

	/// Close a pull request without merging it.
	void close(ref HTTPRequest req)
	{
		changeState(req, PullState.open, PullState.closed, NOT_OPEN);
	}

	/// Open a closed pull request again.
	void reopen(ref HTTPRequest req)
	{
		changeState(req, PullState.closed, PullState.open,
			"Only closed pull requests can be opened again, unless there is another for these branches.");
	}

	/// Change a state from one to another along with a comment, if any. Shows the pull
	/// request again with error if that is not possible.
	void changeState(ref HTTPRequest req, PullState from, PullState to, string error)
	{
		Repository repo;
		Pull pull;
		Viewer viewer = requireManaged(req, repo, pull);
		string entered = Form.parse(req.payload).get("body");
		Nullable!Remark remark = Remark.parse(entered);
		if (remark.isNull || pulls.change(pull, from, to, nullable(viewer.account.get.id)) == false)
		{
			Draft draft = failed(remark.isNull ? REMARK_RULE : error);
			draft.text = entered;
			putPull(req, viewer, repo, pull, draft);
			return;
		}
		if (remark.get.isEmpty == false)
			pulls.comment(pull.id, viewer.account.get.id, remark.get);
		// Pushes to closed ones were not followed
		if (to == PullState.open)
			sync.request(repo.name);
		logInfo("%s set pull request %d of %s to %s", viewer.account.get.name, pull.number, repo.name, to.to!string);
		req.redirect(HTTPStatus.seeOther, pullUrl(pull));
	}

	/// Change the title and description, or show the pull request again.
	void edit(ref HTTPRequest req)
	{
		Repository repo;
		Pull pull;
		Viewer viewer = requireManaged(req, repo, pull);
		Form form = Form.parse(req.payload);
		Nullable!Title title = Title.parse(form.get("title"));
		Nullable!Remark description = Remark.parse(form.get("description"));
		if (title.isNull || description.isNull)
		{
			putPull(req, viewer, repo, pull, failed(title.isNull ? TITLE_RULE : REMARK_RULE));
			return;
		}
		pulls.edit(pull.id, title.get, description.get);
		logInfo("%s edited pull request %d of %s", viewer.account.get.name, pull.number, repo.name);
		req.redirect(HTTPStatus.seeOther, pullUrl(pull));
	}

	/// True if viewer can push to repo.
	bool canPush(ref const Viewer viewer, ref const Repository repo)
	{
		return accounts.access(viewer.account, repo.name) >= Access.write;
	}

	/// True if viewer can close and edit pull, being its author or able to push to its
	/// repository.
	bool canManage(ref const Viewer viewer, ref const Pull pull)
	{
		return viewer.account.isNull == false && (viewer.account.get.id == pull.authorId ||
			accounts.access(viewer.account, pull.repository) >= Access.write);
	}

	/// Pull request named in the URL, and its repository, checked to be readable by viewer.
	Pull findPull(ref HTTPRequest req, ref const Viewer viewer, out Repository repo)
	{
		repo = finder.find(req, viewer);
		long number;
		try
			number = req.params["number"].to!long;
		catch (ConvException) {}
		Nullable!Pull pull = pulls.find(repo.name, number);
		if (pull.isNull)
			throw new HTTPServerException(HTTPStatus.notFound, "Pull request not found");
		return pull.get;
	}

	/// Viewer, who has to be able to manage the pull request named in the URL.
	Viewer requireManaged(ref HTTPRequest req, out Repository repo, out Pull pull)
	{
		Viewer viewer = requireLogin(req, accounts);
		pull = findPull(req, viewer, repo);
		if (canManage(viewer, pull) == false)
			throw new HTTPServerException(HTTPStatus.forbidden, "Only for its author and those who can push here");
		return viewer;
	}

	/// Viewer, who has to be able to push to the repository of the pull request named
	/// in the URL.
	Viewer requirePush(ref HTTPRequest req, out Repository repo, out Pull pull)
	{
		Viewer viewer = requireLogin(req, accounts);
		pull = findPull(req, viewer, repo);
		if (canPush(viewer, repo) == false)
			throw new HTTPServerException(HTTPStatus.forbidden, "Only for those who can push here");
		return viewer;
	}

	/// Repositories that can take changes of source, its origin first.
	Repository[] targetsOf(ref const Viewer viewer, Repository source)
	{
		return finder.named(viewer, [accounts.origin(source.name)]) ~ source;
	}

	/// Branches of the repository named in the URL to merge into another. The latter is
	/// the current branch of the first target when null. Only those who can push there
	/// can publish a branch this way, along with what gets added to it.
	Proposal findProposal(ref HTTPRequest req, ref const Viewer viewer, string from, string into)
	{
		Proposal proposal;
		proposal.source = finder.find(req, viewer);
		if (canPush(viewer, proposal.source) == false)
			throw new HTTPServerException(HTTPStatus.forbidden, "Only for those who can push here");
		Repository[] targets = targetsOf(viewer, proposal.source);
		if (into.length)
		{
			string name = cut(into, ':');
			proposal.into.name = into;
			bool known;
			foreach (ref Repository target; targets)
				if (target.name == name)
				{
					proposal.target = target;
					known = true;
				}
			if (known == false)
				throw new HTTPServerException(HTTPStatus.notFound, "Repository not found");
			proposal.into.commit = requireBranch(proposal.target, into);
		}
		else
		{
			proposal.target = targets[0];
			string head = targets[0].headName();
			Nullable!ObjectId tip = targets[0].branch(head);
			if (tip.isNull == false)
				proposal.into = Target(head, tip.get);
		}
		if (from.length)
			proposal.from = Target(from, requireBranch(proposal.source, from));
		return proposal;
	}

	/// Reply with the form for a pull request, filled with what was entered, or
	/// from the commits if there is no error.
	void putNew(ref HTTPRequest req, ref const Viewer viewer, Proposal proposal, string title,
		string description, string error)
	{
		Ref[] refs = proposal.source.refs();
		string url = pageUrl(proposal.source, "pulls/new");
		Html html = startPage(viewer, limits, proposal.source, Tab.pulls, null);
		html.put(`<div class="panel"><h1 class="panel-title">New pull request</h1>`);
		putNotices(html, error, null);
		html.putf!`<form class="panel-body tools" action="%s"><label>Merge <select name="from">`(url);
		if (proposal.from.name is null)
			html.put(`<option value="" selected>Choose one</option>`);
		putBranchOptions(html, refs, null, null, proposal.from.name);
		html.put(`</select></label> <label>into <select name="into">`);
		foreach (ref Repository target; targetsOf(viewer, proposal.source))
		{
			html.putf!`<optgroup label="%s">`(target.name);
			putBranchOptions(html, target.refs(), target.name ~ ":",
				target == proposal.source ? null : target.name ~ ":",
				target == proposal.target ? proposal.into.name : null);
			html.put(`</optgroup>`);
		}
		html.put(`</select></label> <button class="button">Compare</button></form>`);

		Comparison comparison;
		Repository both;
		if (proposal.isWhole)
		{
			both = proposal.both;
			Target into = proposal.into;
			if (proposal.source != proposal.target)
				into.name = proposal.target.name ~ ":" ~ into.name;
			comparison = putVerdict(html, both, proposal.from, into);
		}
		html.put(`</div>`);
		if (comparison.base.isNull == false)
		{
			if (error is null)
				suggest(both, comparison, proposal.from, title, description);
			html.putf!(`<div class="panel"><form class="panel-body form" method="post" action="%s">`~
				`<input type="hidden" name="from" value="%s"><input type="hidden" name="into" value="%s:%s">`)(
				url, proposal.from.name, proposal.target.name, proposal.into.name);
			putPullFields(html, title, description);
			if (accounts.isPublic(proposal.source.name) == false && proposal.source != proposal.target)
				html.putf!`<p class="muted">Everyone who can read %s will see these changes.</p>`(proposal.target.name);
			html.put(`<button class="button">Create pull request</button></form></div>`);
			putNewCommits(html, both, comparison, proposal.from.commit, refs);
			putNewChanges(html, both, comparison, proposal.from.commit);
		}
		html.put(`</main>`);
		replyPage(req, viewer, proposal.source.name ~ " new pull request", html,
			error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Reply with a pull request, and draft in the form it is from.
	void putPull(ref HTTPRequest req, ref const Viewer viewer, ref const Repository repo, Pull pull, Draft draft)
	{
		string url = pullUrl(pull);
		bool known = viewer.account.isNull == false;
		Comparison comparison = Comparison(nullable(pull.base), repo.divergence(pull.head, pull.base));
		FileStat[] stats;
		Diff diff;
		if (comparison.counts.ahead)
		{
			Span span = Span(nullable(pull.base), pull.head);
			stats = repo.stats(span);
			diff = repo.diff(span, DIFF_LIMIT);
		}
		PullEvent[] events = pulls.events(pull.id);
		Discussion discussion = new Discussion(repo, pull, url, pulls.threads(pull.id), events, diff, known, draft);
		if (draft.spot.isNull == false && discussion.hasDraft == false)
			draft.error = NO_LINE;

		Html html = startPage(viewer, limits, repo, Tab.pulls, null);
		html.putf!`<div class="panel"><div class="panel-title"><h1>#%d %s</h1>`(pull.number, pull.title);
		putState(html, pull.state);
		html.put(`</div>`);
		putNotices(html, discussion.hasDraft ? null : draft.error, null);
		Nullable!ObjectId into = repo.branch(pull.branch);
		if (pull.state == PullState.open && into.isNull == false)
			comparison.counts.behind = repo.divergence(pull.head, into.get).behind;
		html.putf!`<p class="panel-body bar">%s wants to merge %s from `(authorName(pull.author),
			plural(comparison.counts.ahead, "changeset"));
		putSource(html, viewer, pull);
		html.putf!` into <b>%s</b>, created `(pull.branch);
		putAge(html, pull.created);
		if (comparison.counts.behind)
			html.putf!`. It is %d behind`(comparison.counts.behind);
		html.put(`.</p>`);
		if (pull.description.length)
			putMarkdown(html, repo, pull, pull.description);
		else
			html.put(`<p class="panel-body muted">No description.</p>`);
		if (canManage(viewer, pull))
		{
			html.putf!(`<details class="panel-body"><summary>Edit</summary>`~
				`<form class="form" method="post" action="%s/edit">`)(url);
			putPullFields(html, pull.title, pull.description);
			html.put(`<button class="button">Save</button></form></details>`);
		}
		html.put(`</div>`);

		if (comparison.counts.ahead)
			putNewCommits(html, repo, comparison, pull.head, repo.refs());
		string site = siteUrl(req);
		if (site && pull.state == PullState.open)
			html.putf!(`<div class="panel"><h2 class="panel-title">Try it</h2><pre class="panel-body">`~
				`git fetch %s pull/%d/head`~"\n"~`git checkout FETCH_HEAD</pre></div>`)(
				site ~ repoUrl(repo), pull.number);
		foreach (ref PullEvent event; events)
			if (event.thread)
				discussion.putEvent(html, event);
			else
				putEvent(html, repo, pull, event);
		putReviews(html, repo, pull, events);
		// Not for everyone, as trying to merge adds objects
		if (pull.state == PullState.open && canManage(viewer, pull))
			putMerge(html, repo, pull, url, canPush(viewer, repo));
		if (findLeftover(viewer, pull).isNull == false)
		{
			html.put(`<div class="panel"><h2 class="panel-title">Branch</h2><div class="panel-body"><p>`);
			putSource(html, viewer, pull);
			html.putf!(` was merged, so it can be deleted.</p><form method="post" action="%s/delete-branch">`~
				`<button class="button">Delete branch</button></form></div></div>`)(url);
		}
		putCommentForm(html, viewer, pull, url, discussion.hasDraft ? null : draft.text);
		if (comparison.counts.ahead)
		{
			string note = baseNote(comparison);
			if (known)
			{
				html.putf!`<form id="ask" action="%s#draft"></form>`(url);
				note = text(note, note ? " " : null, "Pick a line number to comment on it.");
			}
			putChanges(html, stats, diff, note, discussion);
		}
		html.put(`</main>`);
		replyPage(req, viewer, text(pull.title, " - ", repo.name, " #", pull.number), html,
			draft.error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Write the last review of everyone who made one, if any.
	void putReviews(ref Html html, ref const Repository repo, ref const Pull pull, PullEvent[] events)
	{
		PullEvent[] reviews;
		foreach (ref PullEvent event; events)
		{
			if ((event.kind != PullEvent.Kind.approved && event.kind != PullEvent.Kind.rejected) || event.authorId == 0)
				continue;
			bool replaced;
			foreach (ref PullEvent review; reviews)
				if (review.authorId == event.authorId)
				{
					review = event;
					replaced = true;
				}
			if (replaced == false)
				reviews ~= event;
		}
		if (reviews.length == 0)
			return;
		html.put(`<div class="panel"><h2 class="panel-title">Reviews</h2><ul class="panel-body reviews">`);
		foreach (ref PullEvent review; reviews)
		{
			html.put(`<li>`);
			html.put(review.kind == PullEvent.Kind.approved ? `<span class="label approved">approved</span>` :
				`<span class="label rejected">changes needed</span>`);
			html.putf!`<b>%s</b> `(review.author);
			putAge(html, review.created);
			if (review.commit.get != pull.head)
			{
				html.put(`, for an earlier version, `);
				putHash(html, repo, review.commit.get);
			}
			Nullable!Account account = accounts.find(AccountName.parse(review.author).get);
			if (pull.state == PullState.open && accounts.access(account, repo.name) < Access.write)
				html.put(` <span class="muted">(cannot push here)</span>`);
			html.put(`</li>`);
		}
		html.put(`</ul></div>`);
	}

	/// Write where the changes of a pull request come from, as far as viewer can know.
	void putSource(ref Html html, ref const Viewer viewer, ref const Pull pull)
	{
		if (pull.source == pull.repository)
		{
			html.putf!`<b>%s</b>`(pull.sourceBranch);
			return;
		}
		Repository[] found = finder.named(viewer, [pull.source]);
		if (found.length)
			html.putf!`<a href="%s">%s</a>:<b>%s</b>`(repoUrl(found[0]), found[0].name, pull.sourceBranch);
		else
			html.putf!`<b>%s</b> of a repository that is %s`(pull.sourceBranch, pull.source ? "private" : "gone");
	}

	/// Write the form to comment on a pull request, and to close it or open it again.
	void putCommentForm(ref Html html, ref const Viewer viewer, ref const Pull pull, string url, string entered)
	{
		if (viewer.account.isNull)
		{
			html.putf!`<p class="notice"><a href="/login?next=%s">Log in</a> to comment.</p>`(encodeUrl(url));
			return;
		}
		html.putf!`<div class="panel"><form class="panel-body form" method="post" action="%s/comment">`(url);
		putTextField(html, "Comment", 5, entered);
		html.put(`<p class="muted">Can have Markdown.</p><button class="button">Comment</button>`);
		if (pull.state == PullState.open && viewer.account.get.id != pull.authorId)
			html.putf!(` <button class="button" formaction="%s/approve">Approve</button>`~
				` <button class="button" formaction="%s/reject">Request changes</button>`~
				`<input type="hidden" name="head" value="%s">`)(url, url, pull.head.toString());
		if (canManage(viewer, pull))
		{
			if (pull.state == PullState.open)
				html.putf!` <button class="button" formaction="%s/close">Close</button>`(url);
			else if (pull.state == PullState.closed)
				html.putf!` <button class="button" formaction="%s/reopen">Open again</button>`(url);
		}
		html.put(`</form></div>`);
	}
}

/// Write a table of pull requests, telling the repository of each if mixed.
void putPulls(ref Html html, Pull[] found, bool mixed)
{
	html.putf!(`<div class="scroll"><table class="list"><thead><tr><th>%s</th><th>Title</th><th>Into</th>`~
		`<th>Author</th><th>Created</th></tr></thead><tbody>`)(mixed ? "Repository" : "#");
	foreach (ref Pull pull; found)
	{
		if (mixed)
			html.putf!`<tr><td class="nowrap"><a href="/repos/%s">%s</a> #%d</td><td class="clip">`(
				encodeUrl(pull.repository), pull.repository, pull.number);
		else
			html.putf!`<tr><td>%d</td><td class="clip">`(pull.number);
		if (pull.state != PullState.open)
			putState(html, pull.state);
		html.putf!`<a class="repo" href="%s">%s</a></td><td>%s</td><td>%s</td><td class="nowrap">`(
			pullUrl(pull), pull.title, pull.branch, authorName(pull.author));
		putAge(html, pull.created);
		html.put(`</td></tr>`);
	}
	html.put(`</tbody></table></div>`);
}

private:

/// Commit at the tip of a branch. Throws a 404 if there is no such one.
ObjectId requireBranch(ref const Repository repo, string name)
{
	Nullable!ObjectId tip = repo.branch(name);
	if (tip.isNull)
		throw new HTTPServerException(HTTPStatus.notFound, "Branch not found");
	return tip.get;
}

/// Try to merge pull, without changing its branch.
Trial tryOut(ref const Repository repo, ref const Pull pull)
{
	Trial trial;
	Nullable!ObjectId into = repo.branch(pull.branch);
	if (into.isNull)
	{
		trial.obstacle = "The branch to merge into is gone.";
		return trial;
	}
	trial.into = into.get;
	Nullable!ObjectId base = repo.mergeBase(pull.head, into.get);
	if (base.isNull)
	{
		trial.obstacle = "The branches have no history in common anymore.";
		return trial;
	}
	trial.base = base.get;
	if (base.get == pull.head)
	{
		trial.obstacle = "There is nothing to merge.";
		return trial;
	}
	Merge merge = repo.merge(into.get, pull.head);
	trial.tree = merge.tree;
	if (merge.clean == false)
	{
		trial.obstacle = "There are conflicts, which have to be resolved with git.";
		trial.conflicts = merge.conflicts;
	}
	return trial;
}

/// URL of a pull request.
string pullUrl(ref const Pull pull)
{
	return text("/repos/", encodeUrl(pull.repository), "/pulls/", pull.number);
}

/// Draft having nothing but an error.
Draft failed(string error)
{
	Draft draft;
	draft.error = error;
	return draft;
}

/// Where the line at spot in the commit seen is in the changes of pull, or null if it
/// changed.
Nullable!Spot followSpot(ref const Repository repo, ref const Diff diff, ref const Pull pull, string seen, Spot spot)
{
	try
		foreach (ref const DiffFile file; diff.files)
		{
			if (anchor(file.path) != spot.file)
				continue;
			string path = spot.side == Side.after ? file.path : file.oldPath;
			LineMap map = repo.follow(ObjectId.parse(seen), pull.commit(spot.side), [path]);
			if (map.follow(path, spot.line))
				return nullable(spot);
		}
	catch (GitException) {} // Not a commit, or one that is gone
	return Nullable!Spot();
}

/// Take a title and description from the only commit to merge, or from the branch.
void suggest(ref const Repository repo, Comparison comparison, Target from, out string title, out string description)
{
	import std.string : strip;
	title = from.name;
	if (comparison.counts.ahead != 1)
		return;
	string message = toText(repo.log(from.commit, 1)[0].message);
	string subject = cut(message, '\n');
	Nullable!Title parsed = Title.parse(subject);
	if (parsed.isNull)
		return;
	title = parsed.get.toString();
	description = message.strip;
}

/// Write the fields for the title and description of a pull request.
void putPullFields(ref Html html, string title, string description)
{
	// Browsers drop the first line break of a textarea
	html.putf!(`<label>Title<input name="title" value="%s" maxlength="%d" required></label>`~
		`<label>Description<textarea name="description" rows="8" maxlength="%d">`~"\n"~`%s</textarea></label>`)(
		title, Title.LENGTH_MAX, Remark.LENGTH_MAX, description);
}

/// Write a label for a state.
void putState(ref Html html, PullState state)
{
	string name = state.to!string;
	html.putf!`<span class="label %s">%s</span>`(name, name);
}

/// Write whether an open pull request can be merged, with a button to do it if allowed.
void putMerge(ref Html html, ref const Repository repo, ref const Pull pull, string url, bool allowed)
{
	import std.algorithm.comparison : min;
	/// Most files to list.
	enum size_t FILES_MAX = 20;

	Trial trial = tryOut(repo, pull);
	html.put(`<div class="panel"><h2 class="panel-title">Merge</h2><div class="panel-body">`);
	html.putf!`<p>%s</p>`(trial.obstacle ? trial.obstacle : text("There are no conflicts with ", pull.branch, "."));
	if (trial.conflicts.length)
	{
		html.put(`<ul>`);
		foreach (string path; trial.conflicts[0 .. min($, FILES_MAX)])
			html.putf!`<li>%s</li>`(toText(path));
		if (trial.conflicts.length > FILES_MAX)
			html.putf!`<li>And %d more</li>`(trial.conflicts.length - FILES_MAX);
		html.put(`</ul>`);
	}
	if (trial.obstacle is null && allowed)
		html.putf!(`<form method="post" action="%s/merge"><input type="hidden" name="head" value="%s">`~
			`<button class="button">Merge pull request</button></form>`)(url, pull.head.toString());
	html.put(`</div></div>`);
}

/// Write something that happened to pull, other than comments on lines.
void putEvent(ref Html html, ref const Repository repo, ref const Pull pull, ref const PullEvent event)
{
	string author = authorName(event.author);
	bool hasBody = event.body.length != 0;
	if (hasBody)
		html.putf!`<div class="panel" id="event-%d"><p class="panel-title remark">`(event.id);
	else
		html.putf!`<p class="event" id="event-%d">`(event.id);
	final switch (event.kind)
	{
	case PullEvent.Kind.comment:
		html.putf!`%s commented`(author);
		break;
	case PullEvent.Kind.approved:
		html.putf!`%s approved `(author);
		putHash(html, repo, event.commit.get);
		break;
	case PullEvent.Kind.rejected:
		html.putf!`%s asked for changes to `(author);
		putHash(html, repo, event.commit.get);
		break;
	case PullEvent.Kind.updated:
		html.put(`The branch moved to `);
		putHash(html, repo, event.commit.get);
		break;
	case PullEvent.Kind.closed:
		html.putf!`%s closed this`(author);
		break;
	case PullEvent.Kind.reopened:
		html.putf!`%s opened this again`(author);
		break;
	case PullEvent.Kind.merged:
		if (event.commit.isNull)
		{
			html.put(`This was merged`);
			break;
		}
		html.putf!`%s merged this as `(author);
		putHash(html, repo, event.commit.get);
		break;
	}
	html.put(` `);
	putAge(html, event.created);
	html.put(`</p>`);
	if (hasBody)
	{
		putMarkdown(html, repo, pull, event.body);
		html.put(`</div>`);
	}
}
