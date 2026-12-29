/// Pages to open, discuss, and close issues.
module tharsis.issue_pages;

import std.conv : ConvException, text, to;
import std.typecons : Nullable;
import ddhttpd;
import ddlogger;
import tharsis.accounts : Access, AccountStore;
import tharsis.discussion : authorName, MARKDOWN_HINT, putMarkdown, putState, putTextField, putTitleFields,
	REMARK_RULE, TITLE_RULE;
import tharsis.finder : RepositoryFinder;
import tharsis.git : Repository;
import tharsis.html : encodeUrl, Html;
import tharsis.issues;
import tharsis.limits : VisitorLimits;
import tharsis.locks : Hold, RepositoryLocks, Use;
import tharsis.parts;
import tharsis.pulls : Remark, Title;
import tharsis.references : References;
import tharsis.web;

/// Serves the issues of repositories.
final class IssuePages
{
	///
	this(IssueStore issues, AccountStore accounts, RepositoryFinder finder, RepositoryLocks locks,
		References references, VisitorLimits limits)
	{
		this.issues = issues;
		this.accounts = accounts;
		this.finder = finder;
		this.locks = locks;
		this.references = references;
		this.limits = limits;
	}

	/// Add the issue routes to server.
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
		enum ISSUES = "/repos/:owner/:repo/issues";
		add(ISSUES, &replyList);
		// NOTE: Before the numbers, as the first match counts
		add(ISSUES ~ "/new", &replyNew);
		form(ISSUES ~ "/new", &create);
		add(ISSUES ~ "/:number", &replyIssue);
		form(ISSUES ~ "/:number/comment", &comment);
		form(ISSUES ~ "/:number/close", (ref HTTPRequest req) => changeState(req, IssueState.closed));
		form(ISSUES ~ "/:number/reopen", (ref HTTPRequest req) => changeState(req, IssueState.open));
		form(ISSUES ~ "/:number/edit", &edit);
	}

private:
	IssueStore issues;
	AccountStore accounts;
	RepositoryFinder finder;
	RepositoryLocks locks;
	References references;
	VisitorLimits limits;

	/// Reply with the issues of a repository, by default the open ones.
	void replyList(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = findRepository(req, viewer);
		IssueState current = req.query("state") == "closed" ? IssueState.closed : IssueState.open;
		size_t page = pageNumber(req);
		// One more to know if there is a next page
		Issue[] found = issues.list(repo.name, current, PAGE_SIZE + 1, (page - 1) * PAGE_SIZE);
		bool more = found.length > PAGE_SIZE;
		if (more)
			found = found[0 .. PAGE_SIZE];

		Html html = startPage(viewer, accounts, limits, repo, Tab.issues, null);
		html.putf!(`<div class="panel"><div class="panel-title"><h1>Issues</h1>`~
			`<a class="tools button" href="%s">New issue</a></div><p class="panel-body bar">`)(
			pageUrl(repo, "issues/new"));
		string url = pageUrl(repo, "issues");
		void filter(IssueState state, string query)
		{
			string count = text(issues.count(repo.name, state), " ", state);
			if (state == current)
				html.putf!`<b>%s</b> `(count);
			else
				html.putf!`<a href="%s">%s</a> `(url ~ query, count);
		}
		filter(IssueState.open, null);
		filter(IssueState.closed, "?state=closed");
		html.put(`</p>`);
		if (found.length)
			putIssues(html, found, false);
		else
			html.put(`<p class="panel-body">None here.</p>`);
		html.put(`</div><p class="pager">`);
		url ~= current == IssueState.open ? "?page=" : "?state=closed&page=";
		if (page > 1)
			html.putf!`<a class="button" href="%s%d">&laquo; Newer</a> `(url, page - 1);
		if (more)
			html.putf!`<a class="button" href="%s%d">Older &raquo;</a>`(url, page + 1);
		html.put(`</p></main>`);
		replyPage(req, viewer, repo.name ~ " issues", html);
	}

	/// Reply with the form for an issue.
	void replyNew(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Repository repo = findRepository(req, viewer);
		putNew(req, viewer, repo, null, null, null);
	}

	/// Create an issue, or show the form again.
	void create(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Repository repo = findRepository(req, viewer);
		Hold hold = locks.take(Use.share, repo.name);
		scope(exit) hold.release();
		// Everything could be different after waiting
		viewer = requireLogin(req, accounts);
		repo = findRepository(req, viewer);
		Form form = Form.parse(req.payload);
		Nullable!Title title = Title.parse(form.get("title"));
		Nullable!Remark description = Remark.parse(form.get("description"));
		if (title.isNull || description.isNull)
		{
			putNew(req, viewer, repo, form.get("title"), form.get("description"),
				title.isNull ? TITLE_RULE : REMARK_RULE);
			return;
		}
		long number = issues.add(repo.name, title.get, description.get, viewer.account.get.id);
		logInfo("%s created issue %d of %s", viewer.account.get.name, number, repo.name);
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, text("issues/", number)));
	}

	/// Reply with the form for an issue, filled with what was entered.
	void putNew(ref HTTPRequest req, ref const Viewer viewer, ref const Repository repo, string title,
		string description, string error)
	{
		Html html = startPage(viewer, accounts, limits, repo, Tab.issues, null);
		html.put(`<div class="panel"><h1 class="panel-title">New issue</h1>`);
		putNotices(html, error, null);
		html.putf!`<form class="panel-body form" method="post" action="%s">`(pageUrl(repo, "issues/new"));
		putTitleFields(html, title, description);
		html.put(`<p class="muted">` ~ MARKDOWN_HINT ~ `</p><button class="button">Create issue</button>`~
			`</form></div></main>`);
		replyPage(req, viewer, "New issue of " ~ repo.name, html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Reply with an issue.
	void replyIssue(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo;
		Issue issue = findIssue(req, viewer, repo);
		putIssue(req, viewer, repo, issue, null, null);
	}

	/// Add a comment, or show the issue again.
	void comment(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		Repository repo;
		Issue issue = findIssue(req, viewer, repo);
		string entered = Form.parse(req.payload).get("body");
		Nullable!Remark remark = Remark.parse(entered);
		if (remark.isNull || remark.get.isEmpty)
		{
			putIssue(req, viewer, repo, issue, entered, remark.isNull ? REMARK_RULE : "Write something first.");
			return;
		}
		long id = issues.comment(issue.id, viewer.account.get.id, remark.get);
		logInfo("%s commented on issue %d of %s", viewer.account.get.name, issue.number, repo.name);
		req.redirect(HTTPStatus.seeOther, text(issueUrl(issue), "#event-", id));
	}

	/// Close an issue or open it again, along with a comment, if any. Shows it again if
	/// that is not possible.
	void changeState(ref HTTPRequest req, IssueState to)
	{
		Repository repo;
		Issue issue;
		Viewer viewer = requireManaged(req, repo, issue);
		string entered = Form.parse(req.payload).get("body");
		Nullable!Remark remark = Remark.parse(entered);
		string error;
		if (remark.isNull)
			error = REMARK_RULE;
		else if (issues.change(issue.id, to, viewer.account.get.id, remark.get) == false)
			error = text("It already is ", to, ".");
		if (error)
		{
			putIssue(req, viewer, repo, issue, entered, error);
			return;
		}
		logInfo("%s set issue %d of %s to %s", viewer.account.get.name, issue.number, repo.name, to.to!string);
		req.redirect(HTTPStatus.seeOther, issueUrl(issue));
	}

	/// Change the title and description, or show the issue again.
	void edit(ref HTTPRequest req)
	{
		Repository repo;
		Issue issue;
		Viewer viewer = requireManaged(req, repo, issue);
		Form form = Form.parse(req.payload);
		Nullable!Title title = Title.parse(form.get("title"));
		Nullable!Remark description = Remark.parse(form.get("description"));
		if (title.isNull || description.isNull)
		{
			putIssue(req, viewer, repo, issue, null, title.isNull ? TITLE_RULE : REMARK_RULE);
			return;
		}
		issues.edit(issue.id, title.get, description.get);
		logInfo("%s edited issue %d of %s", viewer.account.get.name, issue.number, repo.name);
		req.redirect(HTTPStatus.seeOther, issueUrl(issue));
	}

	/// True if viewer can close and edit issue, being its author or able to push to its
	/// repository.
	bool canManage(ref const Viewer viewer, ref const Issue issue)
	{
		return viewer.account.isNull == false && (viewer.account.get.id == issue.authorId ||
			accounts.access(viewer.account, issue.repository) >= Access.write);
	}

	/// Repository named in the URL, checked to be readable by viewer, and to keep track of issues.
	Repository findRepository(ref HTTPRequest req, ref const Viewer viewer)
	{
		Repository repo = finder.find(req, viewer);
		if (accounts.hasIssues(repo.name) == false)
			throw new HTTPServerException(HTTPStatus.notFound, "Issues are turned off for this repository");
		return repo;
	}

	/// Issue named in the URL, and its repository, checked to be readable by viewer.
	Issue findIssue(ref HTTPRequest req, ref const Viewer viewer, out Repository repo)
	{
		repo = findRepository(req, viewer);
		long number;
		try
			number = req.params["number"].to!long;
		catch (ConvException) {}
		Nullable!Issue issue = issues.find(repo.name, number);
		if (issue.isNull)
			throw new HTTPServerException(HTTPStatus.notFound, "Issue not found");
		return issue.get;
	}

	/// Viewer, who has to be able to manage the issue named in the URL.
	Viewer requireManaged(ref HTTPRequest req, out Repository repo, out Issue issue)
	{
		Viewer viewer = requireLogin(req, accounts);
		issue = findIssue(req, viewer, repo);
		if (canManage(viewer, issue) == false)
			throw new HTTPServerException(HTTPStatus.forbidden, "Only for its author and those who can push here");
		return viewer;
	}

	/// Reply with an issue, with an error unless null, and what was entered as a comment.
	void putIssue(ref HTTPRequest req, ref const Viewer viewer, ref const Repository repo, ref const Issue issue,
		string entered, string error)
	{
		string url = issueUrl(issue);
		bool managed = canManage(viewer, issue);
		Html html = startPage(viewer, accounts, limits, repo, Tab.issues, null);
		html.putf!`<div class="panel"><div class="panel-title"><h1>#%d %s</h1>`(issue.number, issue.title);
		putState(html, issue.state.to!string);
		html.put(`</div>`);
		putNotices(html, error, null);
		html.putf!`<p class="panel-body bar">%s opened this `(authorName(issue.author));
		putAge(html, issue.created);
		html.put(`.</p>`);
		if (issue.description.length)
			putMarkdown(html, references, repo, "HEAD", issue.description);
		else
			html.put(`<p class="panel-body muted">No description.</p>`);
		if (managed)
		{
			html.putf!(`<details class="panel-body"><summary>Edit</summary>`~
				`<form class="form" method="post" action="%s/edit">`)(url);
			putTitleFields(html, issue.title, issue.description);
			html.put(`<button class="button">Save</button></form></details>`);
		}
		html.put(`</div>`);
		foreach (ref const IssueEvent event; issues.events(issue.id))
			putEvent(html, references, repo, event);

		if (viewer.account.isNull)
			html.putf!`<p class="notice"><a href="/login?next=%s">Log in</a> to comment.</p>`(encodeUrl(url));
		else
		{
			html.putf!`<div class="panel"><form class="panel-body form" method="post" action="%s/comment">`(url);
			putTextField(html, "Comment", 5, entered);
			html.put(`<p class="muted">` ~ MARKDOWN_HINT ~ `</p><button class="button">Comment</button>`);
			if (managed)
			{
				bool open = issue.state == IssueState.open;
				html.putf!` <button class="button" formaction="%s/%s">%s</button>`(
					url, open ? "close" : "reopen", open ? "Close" : "Open again");
			}
			html.put(`</form></div>`);
		}
		html.put(`</main>`);
		replyPage(req, viewer, text(issue.title, " - ", repo.name, " #", issue.number), html,
			error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}
}

/// Write a table of issues, telling the repository of each if mixed.
void putIssues(ref Html html, Issue[] found, bool mixed)
{
	html.putf!(`<div class="scroll"><table class="list"><thead><tr><th>%s</th><th>Title</th>`~
		`<th>Author</th><th>Created</th></tr></thead><tbody>`)(mixed ? "Repository" : "Number");
	foreach (ref Issue issue; found)
	{
		if (mixed)
			html.putf!`<tr><td class="nowrap"><a href="/repos/%s">%s</a> #%d</td>`(
				encodeUrl(issue.repository), issue.repository, issue.number);
		else
			html.putf!`<tr><td>#%d</td>`(issue.number);
		html.put(`<td class="clip">`);
		if (issue.state != IssueState.open)
			putState(html, issue.state.to!string);
		html.putf!`<a class="repo" href="%s">%s</a></td><td>%s</td><td class="nowrap">`(
			issueUrl(issue), issue.title, authorName(issue.author));
		putAge(html, issue.created);
		html.put(`</td></tr>`);
	}
	html.put(`</tbody></table></div>`);
}

private:

/// URL of an issue.
string issueUrl(ref const Issue issue)
{
	return text("/repos/", encodeUrl(issue.repository), "/issues/", issue.number);
}

/// Write something that happened to an issue of repo.
void putEvent(ref Html html, References references, ref const Repository repo, ref const IssueEvent event)
{
	string action;
	final switch (event.kind)
	{
	case IssueEvent.Kind.comment:
		html.putf!`<div class="panel" id="event-%d"><p class="panel-title remark">%s commented `(
			event.id, authorName(event.author));
		putAge(html, event.created);
		html.put(`</p>`);
		putMarkdown(html, references, repo, "HEAD", event.body);
		html.put(`</div>`);
		return;
	case IssueEvent.Kind.closed:
		action = "closed this";
		break;
	case IssueEvent.Kind.reopened:
		action = "opened this again";
		break;
	}
	html.putf!`<p class="event" id="event-%d">%s %s `(event.id, authorName(event.author), action);
	putAge(html, event.created);
	html.put(`</p>`);
}
