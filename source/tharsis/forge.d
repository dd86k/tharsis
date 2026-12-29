/// Repository pages.
module tharsis.forge;

import std.algorithm.searching : canFind;
import std.conv : ConvException, text, to;
import std.traits : EnumMembers;
import std.typecons : Nullable;
import ddhttpd;
import ddlogger;
import tharsis.access_token : AccessToken;
import tharsis.accounts : Access, Account, AccountName, AccountStore;
import tharsis.archive : parseFormat, replyArchive;
import tharsis.blame : putBlame, startBlame;
import tharsis.copies : Copies;
import tharsis.feed : ATOM, feedLink, renderCommitFeed, renderTagFeed;
import tharsis.finder : refuse, RepositoryFinder;
import tharsis.git;
import tharsis.html : encodeUrl, Html;
import tharsis.limits : SearchAccess, VisitorLimited, VisitorLimits, VisitorSlot;
import tharsis.linker : Linker;
import tharsis.locks : Hold, RepositoryLocks, Use;
import tharsis.parts;
import tharsis.protection : Protections;
import tharsis.pull_sync : PullSync;
import tharsis.pulls : PullStore;
import tharsis.pushes : Push, Pushes;
import tharsis.query : GitQuery;
import tharsis.references : References;
import tharsis.release_pages : ReleasePages, releaseUrl;
import tharsis.releases : Release, ReleaseStore;
import tharsis.search : FILE_LINES, PAGE_LINES, putFindings, searchUrl, startSearch;
import tharsis.ssh : SshUrl;
import tharsis.store : PendingRepository, RepositoryName, RepositoryStore, TRASH_DAYS;
import tharsis.transport : isCompressed, Login, parseLogin, parseService, replyAdvertisement,
	replyChallenge, replyReceivePack, replyRefusal, replyUploadPack, REQUEST_LIMIT, Upload;
import tharsis.web;

/// Commits on the summary page.
private enum SUMMARY_SIZE = 10;
/// Biggest file sent raw, which is held in memory.
private enum RAW_LIMIT = 64 * 1024 * 1024;

/// Shown when a repository name is not acceptable.
private enum NAME_RULE = "Names have up to 100 letters, digits, dots, dashes, and underscores, "~
	"starting with a letter or digit, and not ending with a dot.";

/// Shown when the viewer has something of the same name.
private enum NAME_TAKEN = "You already have something of this name.";

/// Shown when a description is not acceptable.
private enum DESCRIPTION_RULE = "The description has to be a short line.";

/// Shown when a branch name is not acceptable.
private enum BRANCH_RULE = "This branch name cannot be used. Try letters, digits, and dashes.";

/// Shown when something cannot be searched for.
private enum SEARCH_RULE = text("Search for a single line, with up to ", SearchText.LENGTH_MAX, " characters.");

/// Shown when a form has a branch that does not exist, or none.
private enum BRANCH_MISSING = "Choose a branch that exists.";

/// What the settings of a repository are filled with.
private struct Settings
{
	/// Name without the owner.
	string name;
	string description;
	/// True if everyone can read.
	bool everyone;
	/// Access by account ID.
	Access[long] members;
	/// True if it keeps track of issues.
	bool issues;
	/// User to add.
	string added;
	/// Access of the user to add.
	Access access = Access.read;
	/// Branch to rename.
	string branch;
	/// New name for it.
	string branchName;
}

/// Serves pages for the repositories of a store.
class Forge
{
	/// Serve store. With accounts, repositories are in a folder for each.
	/// Without, everyone can read everything, and nobody can push. Pushes have
	/// up to pushLimit bytes. sshUrl is shown to accounts unless null.
	this(RepositoryStore store, AccountStore accounts, RepositoryFinder finder, RepositoryLocks locks,
		Copies copies, PullStore pulls, PullSync sync, Pushes pushes, Protections protections, VisitorLimits limits,
		ReleaseStore releases, ReleasePages releasePages, References references, size_t pushLimit,
		Nullable!SshUrl sshUrl)
	{
		this.releases = releases;
		this.releasePages = releasePages;
		this.references = references;
		this.pulls = pulls;
		this.sshUrl = sshUrl;
		this.sync = sync;
		this.pushes = pushes;
		this.protections = protections;
		this.limits = limits;
		this.store = store;
		this.accounts = accounts;
		this.locks = locks;
		this.pushLimit = pushLimit;
		this.finder = finder;
		this.copies = copies;
	}

	/// Add the repository routes to server.
	void addRoutes(HTTPServer server)
	{
		void add(string path, RequestHandler handler)
		{
			RequestHandler limited = limits.limit(handler);
			server.get(path, limited).head(path, limited);
		}
		add("/repos", &replyList);
		add("/repos/", &replyList);
		string repo = accounts ? "/repos/:owner/:repo" : "/repos/:repo";
		add(repo, &replySummary);
		add(repo ~ "/archive", &replyDownload);
		add(repo ~ "/changelog", &replyChangelog);
		add(repo ~ "/changeset/:commit", &replyChangeset);
		add(repo ~ "/compare", &replyCompare);
		add(repo ~ "/blame", &replyBlame);
		add(repo ~ "/files", &replyFiles);
		add(repo ~ "/raw", &replyRaw);
		add(repo ~ "/refs", &replyRefs);
		if (limits.search != SearchAccess.none)
			add(repo ~ "/search", &replySearch);
		if (accounts)
		{
			add("/repos/:owner", &replyOwner);
			// Not under /repos, where any name can be an account
			add("/new", &replyNew);
			void form(string path, RequestHandler handler)
			{
				server.post(path, formHandler(handler));
			}
			form("/new", &createRepository);
			add(repo ~ "/fork", &replyFork);
			form(repo ~ "/fork", &forkRepository);
			add(repo ~ "/forks", &replyForks);
			add(repo ~ "/settings", &replySettings);
			form(repo ~ "/settings", &changeSettings);
			form(repo ~ "/settings/description", &describeRepository);
			form(repo ~ "/settings/issues", &switchIssues);
			form(repo ~ "/settings/branches/default", &chooseBranch);
			form(repo ~ "/settings/branches/protect", (ref HTTPRequest req) => protectBranch(req, true));
			form(repo ~ "/settings/branches/unprotect", (ref HTTPRequest req) => protectBranch(req, false));
			form(repo ~ "/settings/branches/rename", &renameBranch);
			form(repo ~ "/settings/branches/delete", &deleteBranch);
			form(repo ~ "/settings/rename", &renameRepository);
			form(repo ~ "/settings/delete", &deleteRepository);
		}
		// Not limited by add, as readers can send a login instead of having a session
		void feed(string path, RequestHandler handler)
		{
			server.get(path, handler).head(path, handler);
		}
		feed(repo ~ "/changelog.atom", &replyCommitFeed);
		feed(repo ~ "/tags.atom", &replyTagFeed);
		// Asked for by git with the summary URL as clone URL
		server.get(repo ~ "/info/refs", &replyInfoRefs);
		// The other requests of git and uploads are taken here, before their body arrives
		server.requestCheck(&check);
	}

private:
	RepositoryStore store;
	/// Null when browsing a folder
	AccountStore accounts;
	RepositoryFinder finder;
	RepositoryLocks locks;
	Copies copies;
	/// Null when browsing a folder
	PullStore pulls;
	/// Null when browsing a folder
	PullSync sync;
	/// Null when browsing a folder
	Pushes pushes;
	/// Null when browsing a folder
	Protections protections;
	/// Null when browsing a folder
	ReleaseStore releases;
	/// Null when browsing a folder
	ReleasePages releasePages;
	/// Null when browsing a folder
	References references;
	VisitorLimits limits;
	size_t pushLimit;
	Nullable!SshUrl sshUrl;

	/// Reply with all repositories.
	void replyList(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository[] repos;
		if (accounts is null)
			repos = store.list();
		else
			foreach (ref Account owner; accounts.list())
				repos ~= store.ownedBy(owner).list();
		putList(req, viewer, "Repositories", "/repos", finder.readable(viewer, repos));
	}

	/// Reply with the repositories of an account.
	void replyOwner(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Nullable!Account owner = finder.owner(req);
		if (owner.isNull)
			refuse(req, viewer);
		Repository[] repos = finder.readable(viewer, store.ownedBy(owner.get).list());
		// Who has an account is nobody else's business
		if (repos.length == 0 && viewer.manages(owner.get.name ~ "/") == false)
			refuse(req, viewer);
		putList(req, viewer, owner.get.name, "/repos/" ~ encodeUrl(owner.get.name), repos);
	}

	/// Reply with a page at url listing repos, or those matching the "q" argument.
	void putList(ref HTTPRequest req, ref const Viewer viewer, string title, string url, Repository[] all)
	{
		import std.uni : toLower;

		string search = req.query("q");
		string needle = toText(search).toLower;
		Repository[] repos;
		foreach (ref Repository repo; all)
			if (toText(repo.name).toLower.canFind(needle))
				repos ~= repo;

		Html html;
		html.putf!(`<main class="wide"><div class="panel"><div class="panel-title"><h1>%s</h1>`~
			`<form class="tools" action="%s"><input type="search" name="q" value="%s" `~
			`placeholder="Search" aria-label="Search repositories"></form>`)(title, url, search);
		if (viewer.account.isNull == false)
			html.put(`<a class="button" href="/new">New repository</a>`);
		html.put(`</div>`);
		if (repos.length == 0)
			html.put(viewer.accounts && viewer.account.isNull ?
				`<p class="panel-body">No public repositories found. <a href="/login">Log in</a> to see others.</p>` :
				`<p class="panel-body">No repositories found.</p>`);
		else
			putRepositories(html, accounts, repos);
		html.put(`</div></main>`);
		replyPage(req, viewer, title, html);
	}

	/// Reply with the form to create a repository.
	void replyNew(ref HTTPRequest req)
	{
		Viewer viewer = requireLogin(req, accounts);
		putNew(req, viewer, null, null, "main", false, null);
	}

	/// Create a repository of the viewer, or show the form again.
	void createRepository(ref HTTPRequest req)
	{
		import std.string : strip;

		Viewer viewer = requireLogin(req, accounts);
		Form form = Form.parse(req.payload);
		Nullable!Description description = Description.parse(form.get("description"));
		bool everyone = form.ticked("public");
		Nullable!RepositoryName name = RepositoryName.parse(form.get("name").strip);
		Nullable!BranchName branch = BranchName.parse(form.get("branch").strip);
		Nullable!Repository created;
		string error;
		if (name.isNull)
			error = NAME_RULE;
		else if (branch.isNull)
			error = BRANCH_RULE;
		else if (description.isNull)
			error = DESCRIPTION_RULE;
		else
		{
			void prepare(string repository)
			{
				accounts.addRepository(repository, everyone);
			}
			RepositoryStore owned = store.ownedBy(viewer.account.get);
			Hold hold = locks.take(Use.own, owned.fullName(name.get));
			scope(exit) hold.release();
			// The account could be gone after waiting
			viewer = requireLogin(req, accounts);
			created = owned.create(name.get, branch.get, description.get, &prepare);
			if (created.isNull)
				error = NAME_TAKEN;
		}
		if (error)
		{
			putNew(req, viewer, form.get("name"), form.get("description"), form.get("branch"), everyone, error);
			return;
		}
		logInfo("%s created repository %s, public %s", viewer.account.get.name, created.get.name, everyone);
		req.redirect(HTTPStatus.seeOther, repoUrl(created.get));
	}

	/// Reply with the form to create a repository, filled with what was entered.
	void putNew(ref HTTPRequest req, ref const Viewer viewer, string name, string description,
		string branch, bool everyone, string error)
	{
		Html html;
		html.putf!`<main class="narrow"><div class="panel"><h1 class="panel-title">New repository of %s</h1>`(
			viewer.account.get.name);
		putNotices(html, error, null);
		html.put(`<form class="panel-body form" method="post" action="/new">`);
		putNameFields(html, name, description);
		html.putf!(`<label>Default branch<input name="branch" value="%s" maxlength="100" autocomplete="off"`~
			` autocapitalize="none" spellcheck="false" required></label>`)(branch);
		putPublicField(html, everyone);
		html.put(`<button class="button">Create repository</button></form></div></main>`);
		replyPage(req, viewer, "New repository", html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Reply with the form to fork the repository.
	void replyFork(ref HTTPRequest req)
	{
		import std.path : baseName;
		Viewer viewer = requireLogin(req, accounts);
		Repository origin = finder.find(req, viewer);
		putFork(req, viewer, origin, baseName(origin.name), origin.description(), true, null);
	}

	/// Copy the repository to the viewer, or show the form again.
	void forkRepository(ref HTTPRequest req)
	{
		import core.time : seconds;
		import std.string : strip;

		Viewer viewer = requireLogin(req, accounts);
		Repository origin = finder.find(req, viewer);
		Form form = Form.parse(req.payload);
		Nullable!Description description = Description.parse(form.get("description"));
		Nullable!RepositoryName name = RepositoryName.parse(form.get("name").strip);
		bool everyone = form.ticked("public");
		string error;
		if (name.isNull)
			error = NAME_RULE;
		else if (description.isNull)
			error = DESCRIPTION_RULE;
		else
			error = startFork(req, viewer, name.get, description.get, everyone);
		if (error)
		{
			putFork(req, viewer, origin, form.get("name"), form.get("description"), everyone, error);
			return;
		}
		Repository fork = Repository(store.ownedBy(viewer.account.get).fullName(name.get), null);
		// Most are done by then. The rest is waited for by its page
		copies.wait(fork.name, 1.seconds);
		req.redirect(HTTPStatus.seeOther, repoUrl(fork));
	}

	/// Start copying the repository named in the URL to one of viewer called name.
	/// Only public ones can have public copies. Text of the error, or null.
	string startFork(ref HTTPRequest req, Viewer viewer, RepositoryName name, Description description, bool everyone)
	{
		RepositoryStore owned = store.ownedBy(viewer.account.get);
		string fork = owned.fullName(name);
		Repository origin = finder.find(req, viewer);
		if (fork == origin.name)
			return NAME_TAKEN;
		// Only until the origin is written down, which renaming it then changes
		Hold reading = locks.take(Use.share, origin.name);
		scope(exit) reading.release();
		Hold hold = locks.take(Use.own, fork);
		scope(exit) hold.release();
		// Everything could be different after waiting
		viewer = requireLogin(req, accounts);
		origin = finder.find(req, viewer);
		everyone = everyone && accounts.isPublic(origin.name);

		void prepare(string repository)
		{
			accounts.addRepository(repository, everyone, origin.name);
		}
		Nullable!PendingRepository reserved = owned.reserve(name, &prepare);
		if (reserved.isNull)
			return NAME_TAKEN;
		PendingRepository pending = reserved.get;
		string user = viewer.account.get.name;
		void copy()
		{
			scope(failure) pending.cancel(&accounts.removeRepository);
			pending.copyFrom(origin, description);
			Hold publishing = locks.take(Use.own, fork);
			scope(exit) publishing.release();
			pending.publish();
			logInfo("%s forked %s to %s, public %s", user, origin.name, fork, everyone);
		}
		scope(failure) pending.cancel(&accounts.removeRepository);
		if (copies.start(fork, &copy))
			return null;
		pending.cancel(&accounts.removeRepository);
		return "Too many repositories are being copied, try again in a moment.";
	}

	/// Reply with the form to fork origin, filled with what was entered.
	void putFork(ref HTTPRequest req, ref const Viewer viewer, ref const Repository origin, string name,
		string description, bool everyone, string error)
	{
		Html html;
		html.putf!`<main class="narrow"><div class="panel"><h1 class="panel-title">Fork of %s</h1>`(origin.name);
		putNotices(html, error, null);
		html.putf!`<form class="panel-body form" method="post" action="%s">`(pageUrl(origin, "fork"));
		putNameFields(html, name, description);
		if (accounts.isPublic(origin.name))
			putPublicField(html, everyone);
		else
			html.put(`<p class="muted">Starts private, like the original.</p>`);
		html.put(`<button class="button">Fork repository</button></form></div></main>`);
		replyPage(req, viewer, "Fork of " ~ origin.name, html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Reply with the forks of the repository that the viewer can read.
	void replyForks(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		putList(req, viewer, "Forks of " ~ repo.name, pageUrl(repo, "forks"),
			finder.named(viewer, accounts.forks(repo.name)));
	}

	/// Linker for the commit messages of repo.
	Linker linkerOf(ref const Repository repo)
	{
		return references ? references.linker(repo) : new Linker(null);
	}

	/// Reply with the latest changes and readme.
	void replySummary(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		string head = repo.headName();
		Html html = startPage(viewer, accounts, limits, repo, Tab.summary, head);

		html.putf!`<div class="panel"><div class="panel-title"><h1>%s</h1>`(repo.name);
		if (viewer.account.isNull == false)
			html.putf!`<a class="tools button" href="%s">Fork</a>`(pageUrl(repo, "fork"));
		html.put(`</div><dl class="panel-body facts">`);
		string description = repo.description();
		if (description.length)
			html.putf!`<dt>Description:</dt><dd>%s</dd>`(description);
		if (accounts)
		{
			foreach (ref Repository origin; finder.named(viewer, [accounts.origin(repo.name)]))
				html.putf!`<dt>Fork of:</dt><dd><a href="%s">%s</a></dd>`(repoUrl(origin), origin.name);
			Repository[] forks = finder.named(viewer, accounts.forks(repo.name));
			if (forks.length)
				html.putf!`<dt>Forks:</dt><dd><a href="%s">%d</a></dd>`(pageUrl(repo, "forks"), forks.length);
			foreach (ref Release latest; releases.list(repo.name, 1, 0))
				html.putf!`<dt>Latest release:</dt><dd><a href="%s">%s</a></dd>`(
					releaseUrl(repo, latest.number), latest.title);
		}
		string site = siteUrl(req);
		if (site)
			html.putf!`<dt>Clone URL:</dt><dd><code class="copy">%s</code></dd>`(site ~ repoUrl(repo));
		// Visitors have no key
		if (sshUrl.isNull == false && viewer.account.isNull == false)
			html.putf!`<dt>SSH URL:</dt><dd><code class="copy">%s</code></dd>`(sshUrl.get.of(repo));
		Ref[] refs = repo.refs();
		size_t tags;
		foreach (ref Ref item; refs)
			if (item.kind == Ref.Kind.tag)
				tags++;
		string commitFeed = pageUrl(repo, "changelog.atom");
		string tagFeed = pageUrl(repo, "tags.atom");
		string feeds = feedLink(commitFeed, "Changelog") ~ feedLink(tagFeed, "Tags");
		html.putf!(`<dt>Default branch:</dt><dd>%s</dd>`~
			`<dt>Branches:</dt><dd>%d</dd><dt>Tags:</dt><dd>%d</dd>`~
			`<dt>Feeds:</dt><dd><a href="%s">Changelog</a> &middot; <a href="%s">Tags</a></dd></dl></div>`)(
			head, refs.length - tags, tags, commitFeed, tagFeed);

		Nullable!ObjectId tip = repo.resolve(RevisionName.parse("HEAD").get);
		if (tip.isNull)
		{
			if (refs.length > tags)
			{
				html.putf!`<p class="notice">The default branch, %s, does not exist, but others do.`(head);
				if (accounts && viewer.manages(repo.name))
					html.putf!` <a href="%s#branches">Choose another</a>`(pageUrl(repo, "settings"));
				html.put(`</p></main>`);
			}
			else
			{
				if (accounts && accounts.access(viewer.account, repo.name) >= Access.write)
					putFirstPush(html, site ? site ~ repoUrl(repo) : null, head);
				putEmpty(html, head);
			}
			replyPage(req, viewer, repo.name, html, HTTPStatus.ok, feeds);
			return;
		}

		html.put(`<div class="panel"><h2 class="panel-title">Latest Changes</h2>`);
		putCommits(html, linkerOf(repo), repo, repo.log(tip.get, SUMMARY_SIZE), refs, false);
		html.putf!`<p class="panel-body"><a href="%s">Full changelog &raquo;</a></p></div>`(
			pageUrl(repo, "changelog"));

		TreeEntry readme = findReadme(repo.tree(tip.get));
		if (readme.name)
			putReadme(html, repo, head, readme);
		html.put(`</main>`);
		replyPage(req, viewer, repo.name, html, HTTPStatus.ok, feeds);
	}

	/// Reply with a page of commits from the "at" revision, only those that changed the "path"
	/// argument unless it is the root.
	void replyChangelog(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		Nullable!Target found = findTarget(req, repo);
		TreePath path = findPath(req);
		string title = path.isRoot ? repo.name ~ " changelog" : text(repo.name, "/", path, " history");
		if (found.isNull)
		{
			Html html = startPage(viewer, accounts, limits, repo, Tab.changelog, null);
			putEmpty(html, repo.headName());
			replyPage(req, viewer, title, html);
			return;
		}

		Target target = found.get;
		size_t page = pageNumber(req);
		// One more to know if there is a next page
		Commit[] commits = repo.log(target.commit, PAGE_SIZE + 1, (page - 1) * PAGE_SIZE, path);
		bool more = commits.length > PAGE_SIZE;
		if (more)
			commits = commits[0 .. PAGE_SIZE];
		Ref[] refs = repo.refs();

		Html html = startPage(viewer, accounts, limits, repo, Tab.changelog, target.name);
		html.put(`<div class="panel"><div class="panel-title"><h1>`);
		string head = repo.headName();
		if (path.isRoot)
			html.putf!`Changelog of %s</h1>`(target.name);
		else
		{
			html.put(`History of `);
			putBreadcrumbs(html, repo, target, path);
			html.put(`</h1>`);
		}
		if (path.isRoot && target.name != head)
			html.putf!`<a class="button" href="%s">Compare with %s</a>`(compareUrl(repo, target.name, head), head);
		string feed = fileUrl(repo, "changelog.atom", target.name, path);
		html.putf!`<a class="button" href="%s">Feed</a>`(feed);
		putSwitcher(html, pageUrl(repo, "changelog"), refs, target.name, path);
		html.put(`</div>`);
		if (commits.length)
			putCommits(html, linkerOf(repo), repo, commits, refs, path.isRoot,
				path.isRoot ? null : anchor(path.toString()));
		else
			html.putf!`<p class="panel-body">%s</p>`(
				page > 1 ? "No more changesets." : "No changesets have this path.");
		if (path.isRoot == false && commits.length && more == false)
		{
			Commit first = commits[$ - 1];
			Nullable!TreePath old = repo.renamedFrom(first, path);
			if (old.isNull == false)
				html.putf!`<p class="panel-body">It was <a href="%s">%s</a> before that.</p>`(
					fileUrl(repo, "changelog", first.parents[0].toString(), old.get), old.get.toString());
		}
		html.put(`</div><p class="pager">`);
		string url = fileUrl(repo, "changelog", target.name, path) ~ "&page=";
		if (page > 1)
			html.putf!`<a class="button" href="%s%d">&laquo; Newer</a> `(url, page - 1);
		if (more)
			html.putf!`<a class="button" href="%s%d">Older &raquo;</a>`(url, page + 1);
		html.put(`</p></main>`);
		replyPage(req, viewer, title, html, HTTPStatus.ok, feedLink(feed, title));
	}

	/// Reply with a feed of the commits of the "at" revision, only those that changed the "path"
	/// argument unless it is the root.
	void replyCommitFeed(ref HTTPRequest req)
	{
		Repository repo;
		if (findForReader(req, repo))
			replyFeed(req, (string site) => renderCommitFeed(site, repo, findTarget(req, repo), findPath(req)));
	}

	/// Reply with a feed of the tags.
	void replyTagFeed(ref HTTPRequest req)
	{
		Repository repo;
		if (findForReader(req, repo))
			replyFeed(req, (string site) => renderTagFeed(site, repo));
	}

	/// Reply with the feed that render gives for the scheme and host of links.
	static void replyFeed(ref HTTPRequest req, scope string delegate(string site) render)
	{
		string site = siteUrl(req);
		if (site is null)
			throw new HTTPServerException(HTTPStatus.badRequest, "Feeds need a valid Host header");
		string feed = render(site);
		req.addHeader("X-Content-Type-Options", "nosniff")
			.addHeader("Cache-Control", "private, no-cache");
		req.reply(HTTPStatus.ok, HTTPReply.copyBuffer(feed), ATOM ~ "; charset=utf-8");
	}

	/// Reply with a commit and its changes.
	void replyChangeset(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		Target target = parseTarget(repo, req.params["commit"]);
		Commit commit = repo.log(target.commit, 1)[0];

		Html html = startPage(viewer, accounts, limits, repo, Tab.changelog, commit.id.toString());
		html.putf!(`<div class="panel"><div class="panel-title"><h1>Changeset %s</h1>`~
			`<a class="tools button" href="%s">Browse files</a></div>`~
			`<pre class="panel-body message">`)(
			commit.id.brief, fileUrl(repo, "files", commit.id.toString(), TreePath()));
		html.put(linkerOf(repo).link(commit.message, commit.committed));
		html.putf!(`</pre><dl class="panel-body facts">`~
			`<dt>Author:</dt><dd>%s &lt;%s&gt;</dd><dt>Date:</dt><dd>`)(commit.author, commit.email);
		putAge(html, commit.time);
		html.putf!`</dd><dt>Changeset:</dt><dd class="hash">%s</dd>`(commit.id.toString());
		foreach (ref ObjectId parent; commit.parents)
		{
			html.put(`<dt>Parent:</dt><dd>`);
			putHash(html, repo, parent);
			html.put(`</dd>`);
		}
		foreach (ref Ref item; repo.refs())
			if (item.commit == commit.id)
			{
				html.putf!`<dt>%s:</dt><dd>`(item.kind == Ref.Kind.tag ? "Tag" : "Branch");
				putLabel(html, repo, item);
				html.put(`</dd>`);
			}
		html.put(`</dl></div>`);
		putChanges(html, repo, commit.span,
			commit.parents.length > 1 ? "Merge, compared with its first parent." : null);
		html.put(`</main>`);
		replyPage(req, viewer, text(repo.name, " changeset ", commit.id.brief), html);
	}

	/// Reply with what the "from" revision has that the "into" one, by default the
	/// current branch, lacks.
	void replyCompare(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		string title = repo.name ~ " compare";
		Nullable!Target found = findTarget(req, repo, "into");
		if (found.isNull)
		{
			Html html = startPage(viewer, accounts, limits, repo, Tab.changelog, null);
			putEmpty(html, repo.headName());
			replyPage(req, viewer, title, html);
			return;
		}

		Target into = found.get;
		Target from;
		if (string name = req.query("from"))
			if (name.length)
				from = parseTarget(repo, name);
		Ref[] refs = repo.refs();

		Html html = startPage(viewer, accounts, limits, repo, Tab.changelog, from.name);
		html.putf!(`<div class="panel"><h1 class="panel-title">Compare</h1>`~
			`<form class="panel-body tools" action="%s"><label>Changes from <select name="from">`)(
			pageUrl(repo, "compare"));
		putRefOptions(html, refs, from.name);
		html.put(`</select></label> <label>into <select name="into">`);
		putRefOptions(html, refs, into.name);
		html.put(`</select></label> <button class="button">Compare</button>`);
		if (from.name)
			html.putf!` <a class="button" href="%s">Swap</a>`(compareUrl(repo, into.name, from.name));
		if (from.name && accounts && accounts.access(viewer.account, repo.name) >= Access.write)
			foreach (ref Ref item; refs)
				if (item.name == from.name && item.kind == Ref.Kind.branch)
					html.putf!` <a class="button" href="%s?from=%s">Open pull request</a>`(
						pageUrl(repo, "pulls/new"), encodeUrl(item.path));
		html.put(`</form>`);
		Comparison comparison;
		if (from.name)
			comparison = putVerdict(html, repo, from, into);
		html.put(`</div>`);
		if (comparison.base.isNull == false)
		{
			putNewCommits(html, linkerOf(repo), repo, comparison, from.commit, refs);
			putNewChanges(html, repo, comparison, from.commit);
		}
		html.put(`</main>`);
		replyPage(req, viewer, title, html);
	}

	/// Reply with the directory or file at the "path" argument.
	void replyFiles(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		Nullable!Target found = findTarget(req, repo);
		TreePath path = findPath(req);
		if (found.isNull)
		{
			Html html = startPage(viewer, accounts, limits, repo, Tab.files, null);
			putEmpty(html, repo.headName());
			replyPage(req, viewer, repo.name ~ " files", html);
			return;
		}

		Target target = found.get;
		TreeEntry entry = TreeEntry(TreeEntry.Kind.directory, target.commit);
		if (path.isRoot == false)
			entry = findEntry(repo, target, path);

		Html html = startPage(viewer, accounts, limits, repo, Tab.files, target.name);
		html.put(`<div class="panel"><div class="panel-title"><h1>`);
		putBreadcrumbs(html, repo, target, path);
		html.put(`</h1>`);
		if (entry.kind == TreeEntry.Kind.file)
			html.putf!`<a class="button" href="%s">Blame</a>`(fileUrl(repo, "blame", target.name, path));
		if (path.isRoot == false)
			html.putf!`<a class="button" href="%s">History</a>`(fileUrl(repo, "changelog", target.name, path));
		if (path.isRoot == false && entry.kind == TreeEntry.Kind.directory && limits.canSearch(viewer))
			html.putf!`<a class="button" href="%s">Search</a>`(fileUrl(repo, "search", target.name, path));
		if (path.isRoot)
			foreach (ArchiveFormat format; [EnumMembers!ArchiveFormat])
				html.putf!`<a class="button" href="%s">Download .%s</a>`(archiveUrl(repo, target.name, format),
					cast(string)format);
		putSwitcher(html, pageUrl(repo, "files"), repo.refs(), target.name, path);
		html.put(`</div>`);
		final switch (entry.kind)
		{
		case TreeEntry.Kind.directory:
			putDirectory(html, repo, target, path, repo.tree(entry.id));
			break;
		case TreeEntry.Kind.file:
		case TreeEntry.Kind.symlink:
			putFile(html, repo, target, path, entry);
			break;
		case TreeEntry.Kind.submodule:
			html.putf!`<p class="panel-body">Submodule at <span class="hash">%s</span></p>`(
				entry.id.toString());
			break;
		}
		html.put(`</div></main>`);
		replyPage(req, viewer, text(repo.name, "/", path), html);
	}

	/// Reply with the file at the "path" argument, and the changeset each line comes from.
	void replyBlame(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		Nullable!Target found = findTarget(req, repo);
		TreePath path = findPath(req);
		if (found.isNull || path.isRoot)
			throw new HTTPServerException(HTTPStatus.notFound);
		Target target = found.get;
		TreeEntry entry = findEntry(repo, target, path);
		if (entry.kind != TreeEntry.Kind.file)
			throw new HTTPServerException(HTTPStatus.notFound);

		string title = text(repo.name, "/", path, " blame");
		Html html = startPage(viewer, accounts, limits, repo, Tab.files, target.name);
		html.put(`<div class="panel"><div class="panel-title"><h1>Blame of `);
		putBreadcrumbs(html, repo, target, path);
		html.putf!`</h1><a class="button" href="%s">File</a><a class="button" href="%s">History</a>`(
			fileUrl(repo, "files", target.name, path), fileUrl(repo, "changelog", target.name, path));
		putSwitcher(html, pageUrl(repo, "blame"), repo.refs(), target.name, path);
		html.put(`</div>`);
		string content = entry.size > VIEW_LIMIT ? null : repo.blob(entry.id);
		if (entry.size > VIEW_LIMIT || isBinary(content))
		{
			html.putf!`<p class="panel-body">%s</p></div></main>`(
				entry.size > VIEW_LIMIT ? "This file is too big to show." : "This is a binary file.");
			replyPage(req, viewer, title, html);
			return;
		}

		VisitorSlot slot = viewer.account.isNull ? limits.takeBlame(req) : null;
		GitQuery query = startBlame(repo, target.commit, path);
		string render()
		{
			putBlame(html, linkerOf(repo), repo, query, content);
			html.put(`</div></main>`);
			return html.data;
		}
		replyQuery(req, viewer, title, query, slot, &render);
	}

	/// Send the page that render gives once query is over. Releases slot after, unless it is null.
	void replyQuery(ref HTTPRequest req, ref const Viewer viewer, string title, GitQuery query,
		VisitorSlot slot, string delegate() render)
	{
		void done()
		{
			if (slot)
				slot.release();
			query.stop();
		}
		string content()
		{
			return query.advance() ? render() : null;
		}
		replyPageLater(req, viewer, title, &content, &done);
	}

	/// Reply with the bytes of the file at the "path" argument.
	void replyRaw(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		Nullable!Target target = findTarget(req, repo);
		TreePath path = findPath(req);
		if (target.isNull || path.isRoot)
			throw new HTTPServerException(HTTPStatus.notFound);
		TreeEntry entry = findEntry(repo, target.get, path);
		if (entry.kind != TreeEntry.Kind.file && entry.kind != TreeEntry.Kind.symlink)
			throw new HTTPServerException(HTTPStatus.notFound);
		if (entry.size > RAW_LIMIT)
			throw new HTTPServerException(HTTPStatus.contentTooLarge);

		string content = repo.blob(entry.id);
		string type = imageType(path.name);
		if (type is null)
			type = isBinary(content) ?
				ContentType.applicationOctetStream : "text/plain; charset=utf-8";
		// NOTE: Files are untrusted, they must never run as a page of this site
		req.addHeader("X-Content-Type-Options", "nosniff")
			.addHeader("Cache-Control", "private, no-cache")
			.addHeader("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; sandbox");
		req.reply(HTTPStatus.ok, HTTPReply.copyBuffer(content), type);
	}

	/// Reply with the lines having the "q" argument in the files at the "path" argument.
	void replySearch(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		if (limits.canSearch(viewer) == false)
			throw new LoginRequired(req);
		Repository repo = finder.find(req, viewer);
		string title = repo.name ~ " search";
		Nullable!Target found = findTarget(req, repo);
		TreePath path = findPath(req);
		if (found.isNull)
		{
			Html html = startPage(viewer, accounts, limits, repo, Tab.search, null);
			putEmpty(html, repo.headName());
			replyPage(req, viewer, title, html);
			return;
		}

		Target target = found.get;
		size_t count = FILE_LINES;
		if (path.isRoot == false && findEntry(repo, target, path).kind == TreeEntry.Kind.file)
			count = PAGE_LINES;
		string asked = req.query("q");
		bool matchCase = req.query("case").length != 0;
		Nullable!SearchText wanted = SearchText.parse(asked);

		Html html = startPage(viewer, accounts, limits, repo, Tab.search, target.name);
		html.putf!(`<div class="panel"><h1 class="panel-title">Search</h1><form class="panel-body tools" action="%s">`~
			`<input type="search" name="q" value="%s" maxlength="%d" aria-label="Text to find" required%s> `)(
			pageUrl(repo, "search"), asked, SearchText.LENGTH_MAX, asked.length ? "" : " autofocus");
		if (path.isRoot == false)
			html.putf!`<input type="hidden" name="path" value="%s">`(path.toString());
		html.put(`<label>in <select name="at">`);
		putRefOptions(html, repo.refs(), target.name);
		html.put(`</select></label> <label><input type="checkbox" name="case"`);
		html.put(matchCase ? ` checked>` : `>`);
		html.put(` Match case</label> <button class="button">Search</button></form>`);
		if (path.isRoot == false)
		{
			html.put(`<p class="panel-body">Only in `);
			putBreadcrumbs(html, repo, target, path);
			html.putf!` &middot; <a href="%s">Search everywhere</a></p>`(wanted.isNull ?
				fileUrl(repo, "search", target.name, TreePath()) :
				searchUrl(repo, target.name, TreePath(), wanted.get, matchCase));
		}
		html.put(`</div>`);
		if (wanted.isNull)
		{
			putNotices(html, asked.length ? SEARCH_RULE : null, null);
			html.put(`</main>`);
			replyPage(req, viewer, title, html, asked.length ? HTTPStatus.badRequest : HTTPStatus.ok);
			return;
		}

		VisitorSlot slot = viewer.account.isNull ? limits.takeSearch(req) : null;
		// One more to know if there are others
		GitQuery search = startSearch(repo, target.commit, wanted.get, matchCase, path, count + 1);
		string render()
		{
			putFindings(html, repo, target, search, wanted.get, matchCase, count);
			html.put(`</main>`);
			return html.data;
		}
		replyQuery(req, viewer, title, search, slot, &render);
	}

	/// Reply with all files of the "at" revision, as an archive of the kind in the "format" argument.
	void replyDownload(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		Nullable!ArchiveFormat format = parseFormat(req.query("format"));
		if (format.isNull)
			throw new HTTPServerException(HTTPStatus.badRequest, "The format has to be tar.gz or zip");
		Nullable!Target target = findTarget(req, repo);
		if (target.isNull)
			throw new HTTPServerException(HTTPStatus.notFound);
		VisitorSlot slot = viewer.account.isNull ? limits.takeArchive(req) : null;
		replyArchive(req, repo, target.get, format.get, slot);
	}

	/// Reply with all branches and tags.
	void replyRefs(ref HTTPRequest req)
	{
		Viewer viewer = identify(req, accounts);
		Repository repo = finder.find(req, viewer);
		Ref[] refs = repo.refs();
		Html html = startPage(viewer, accounts, limits, repo, Tab.refs, null);
		long[string] numbers;
		if (accounts)
			numbers = releases.numbers(repo.name);
		bool writes = accounts && accounts.access(viewer.account, repo.name) >= Access.write;
		void putLinks(ref const Ref item)
		{
			if (long *number = item.path in numbers)
				html.putf!` &middot; <a href="%s">Release</a>`(releaseUrl(repo, *number));
			else if (writes)
				html.putf!` &middot; <a href="%s?tag=%s">Create release</a>`(
					pageUrl(repo, "releases/new"), encodeUrl(item.path));
		}
		Linker linker = linkerOf(repo);
		putRefs(html, linker, repo, refs, Ref.Kind.branch, "Branches");
		putRefs(html, linker, repo, refs, Ref.Kind.tag, "Tags", &putLinks);
		html.put(`</main>`);
		replyPage(req, viewer, repo.name ~ " branches and tags", html, HTTPStatus.ok,
			feedLink(pageUrl(repo, "tags.atom"), "Tags"));
	}

	/// Reply to a client starting a clone, fetch, or push.
	void replyInfoRefs(ref HTTPRequest req)
	{
		Nullable!Service service = parseService(req.query("service"));
		if (service.isNull)
		{
			replyRefusal(req, "This server needs a Git client with smart HTTP support.");
			return;
		}
		Repository repo;
		string user;
		if (findForGit(req, service.get, repo, user) == false)
			return;
		try
			if (user is null)
			{
				limits.count(req);
				// Only here can git show why it is refused
				limits.takeClone(req).release();
			}
		catch (VisitorLimited ex)
		{
			replyRefusal(req, ex.msg, HTTPStatus.tooManyRequests);
			return;
		}
		replyAdvertisement(req, repo, service.get);
	}

	/// Decide on a request before its body arrives, as a ddhttpd requestCheck. Gives
	/// accounts more room for forms.
	bool check(ref HTTPRequest req)
	{
		import std.array : split;

		if (req.method != "POST")
			return true;
		// Like "/repos/alice/tools/git-upload-pack"
		string[] parts = req.path.split('/');
		if (parts.length == (accounts ? 5 : 4) && parts[1] == "repos")
		{
			Nullable!Service service = parseService(parts[$ - 1]);
			if (service.isNull == false)
			{
				// There is no route to fill these
				req.params = accounts ? ["owner": parts[2], "repo": parts[3]] : ["repo": parts[2]];
				return receive(req, service.get);
			}
		}
		// Like "/repos/alice/tools/releases/1/files"
		if (accounts && parts.length == 7 && parts[1] == "repos" && parts[4] == "releases" && parts[6] == "files")
		{
			req.params = ["owner": parts[2], "repo": parts[3], "number": parts[5]];
			releasePages.receive(req);
			return true;
		}
		if (identify(req, accounts).account.isNull == false)
			req.maxUploadSize(FORM_LIMIT);
		return true;
	}

	/// Keep what git sends to service in a file, then reply. False if it was answered
	/// already, without taking any.
	bool receive(ref HTTPRequest req, Service service)
	{
		import std.stdio : File;

		bool compressed = isCompressed(req, service);
		Repository repo;
		string user;
		if (findForGit(req, service, repo, user) == false)
			return false;
		VisitorSlot slot;
		if (user is null)
		{
			limits.count(req);
			slot = limits.takeClone(req);
		}
		void release()
		{
			if (slot)
				slot.release();
		}
		scope(failure) release();

		size_t limit = service == Service.push ? pushLimit : REQUEST_LIMIT;
		// Folders that are only browsed are not for writing
		Upload upload = new Upload(accounts ? store.temporaryFile() : File.tmpfile(), compressed, limit);
		void finished(ref HTTPRequest whole)
		{
			// Git has the file open by itself
			scope(exit) upload.close();
			if (service == Service.push)
				replyPush(whole, upload);
			else
				replyFetch(whole, upload, &release);
		}
		void aborted()
		{
			upload.close();
			release();
		}
		req.maxUploadSize(limit);
		req.streamBody(&upload.write, &finished, &aborted);
		return true;
	}

	/// Reply to a client fetching objects. Call ended once done, even if this fails.
	void replyFetch(ref HTTPRequest req, Upload upload, void delegate() ended)
	{
		scope(failure) ended();
		Repository repo;
		string user;
		// It could be gone, or not theirs to read, since the request started
		if (findForGit(req, Service.fetch, repo, user))
			replyUploadPack(req, repo, upload, ended);
		else
			ended();
	}

	/// Reply to a client pushing.
	void replyPush(ref HTTPRequest req, Upload upload)
	{
		Repository repo;
		string user;
		if (findForGit(req, Service.push, repo, user) == false)
			return;
		Hold hold = locks.take(Use.share, repo.name);
		scope(failure) hold.release();
		// It could be gone, or not theirs to push to, after waiting
		if (findForGit(req, Service.push, repo, user))
		{
			Push push = pushes.begin(repo, user, siteUrl(req));
			replyReceivePack(req, repo, user, push.guard, upload, hold, &push.finish);
		}
		else
			hold.release();
	}

	/// Reply with the settings of the repository.
	void replySettings(ref HTTPRequest req)
	{
		Repository repo;
		Viewer viewer = requireManager(req, repo);
		putSettings(req, viewer, repo, currentSettings(repo), null);
	}

	/// Settings of repo as they are.
	Settings currentSettings(ref const Repository repo)
	{
		import std.path : baseName;
		return Settings(baseName(repo.name), repo.description(), accounts.isPublic(repo.name),
			accounts.members(repo.name), accounts.hasIssues(repo.name));
	}

	/// Change who can use the repository, or show the form again.
	void changeSettings(ref HTTPRequest req)
	{
		import std.string : strip;

		Repository repo;
		Hold hold;
		Viewer viewer = takeManaged(req, Use.edit, null, repo, hold);
		scope(exit) hold.release();
		Form form = Form.parse(req.payload);
		Settings settings = currentSettings(repo);
		settings.everyone = form.ticked("public");
		foreach (long id; settings.members.keys)
			// Members added since the form was shown are not in it
			if (string access = form.get(accessField(id)))
				settings.members[id] = parseAccess(access);

		settings.added = form.get("name").strip;
		if (settings.added.length)
		{
			settings.access = parseAccess(form.get("access"));
			Nullable!AccountName name = AccountName.parse(settings.added);
			Nullable!Account user = name.isNull ? Nullable!Account() : accounts.find(name.get);
			if (user.isNull)
			{
				putSettings(req, viewer, repo, settings, "There is no user of this name. Nothing was saved yet.");
				return;
			}
			settings.members[user.get.id] = settings.access;
		}
		accounts.setAccess(repo.name, settings.everyone, settings.members);
		logInfo("%s changed who can use %s, public %s", viewer.account.get.name, repo.name, settings.everyone);
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "settings") ~ "?saved=1");
	}

	/// Change the description of the repository, or show the settings again.
	void describeRepository(ref HTTPRequest req)
	{
		Repository repo;
		Hold hold;
		Viewer viewer = takeManaged(req, Use.edit, null, repo, hold);
		scope(exit) hold.release();
		Settings settings = currentSettings(repo);
		settings.description = Form.parse(req.payload).get("description");
		Nullable!Description description = Description.parse(settings.description);
		if (description.isNull)
		{
			putSettings(req, viewer, repo, settings, DESCRIPTION_RULE);
			return;
		}
		repo.describe(description.get);
		logInfo("%s changed the description of %s", viewer.account.get.name, repo.name);
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "settings") ~ "?saved=1");
	}

	/// Turn the issues of the repository on or off.
	void switchIssues(ref HTTPRequest req)
	{
		Repository repo;
		Hold hold;
		Viewer viewer = takeManaged(req, Use.edit, null, repo, hold);
		scope(exit) hold.release();
		bool enabled = Form.parse(req.payload).ticked("issues");
		accounts.setIssues(repo.name, enabled);
		logInfo("%s turned the issues of %s %s", viewer.account.get.name, repo.name, enabled ? "on" : "off");
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "settings") ~ "?saved=1");
	}

	/// Change the default branch, or show the settings again.
	void chooseBranch(ref HTTPRequest req)
	{
		Repository repo;
		Hold hold;
		Viewer viewer = takeManaged(req, Use.edit, null, repo, hold);
		scope(exit) hold.release();
		Nullable!Ref branch = findBranch(repo, Form.parse(req.payload).get("branch"));
		string current = repo.currentBranch();
		string error;
		if (branch.isNull)
			error = BRANCH_MISSING;
		else if (current && repo.isCheckedOut(current))
			error = "The default branch is checked out on the server, so only git can change it there.";
		if (error)
		{
			putSettings(req, viewer, repo, currentSettings(repo), error);
			return;
		}
		repo.switchTo(branch.get.path, viewer.account.get.name);
		logInfo("%s changed the default branch of %s to %s", viewer.account.get.name, repo.name, branch.get.path);
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "settings") ~ "?saved=1");
	}

	/// Protect a branch, or stop that, or show the settings again.
	void protectBranch(ref HTTPRequest req, bool on)
	{
		Repository repo;
		Hold hold;
		// Pushes keep the rules they started with, so there can be none
		Viewer viewer = takeManaged(req, Use.own, null, repo, hold);
		scope(exit) hold.release();
		string branch = Form.parse(req.payload).get("branch");
		// Those that are gone can still have a rule to remove
		if (findBranch(repo, branch).isNull && (on || protections.list(repo).canFind(branch) == false))
		{
			putSettings(req, viewer, repo, currentSettings(repo), BRANCH_MISSING);
			return;
		}
		protections.set(repo.name, branch, on);
		logInfo("%s %s branch %s of %s", viewer.account.get.name, on ? "protected" : "stopped protecting", branch,
			repo.name);
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "settings") ~ "?saved=1");
	}

	/// Rename a branch, also in pull requests, or show the settings again.
	void renameBranch(ref HTTPRequest req)
	{
		import std.string : strip;

		Repository repo;
		Hold hold;
		// NOTE: A pull request being created right now can keep the old name
		Viewer viewer = takeManaged(req, Use.edit, null, repo, hold);
		scope(exit) hold.release();
		Form form = Form.parse(req.payload);
		Settings settings = currentSettings(repo);
		settings.branch = form.get("branch");
		settings.branchName = form.get("name").strip;
		Nullable!Ref branch = findBranch(repo, settings.branch);
		Nullable!BranchName name = BranchName.parse(settings.branchName);
		string error;
		if (branch.isNull)
			error = BRANCH_MISSING;
		else if (name.isNull)
			error = BRANCH_RULE;
		else if (repo.renameBranch(branch.get.path, name.get, viewer.account.get.name) == false)
			error = "Another branch is in the way of this name.";
		if (error)
		{
			putSettings(req, viewer, repo, settings, error);
			return;
		}
		pulls.renameBranch(repo.name, branch.get.path, name.get.toString());
		protections.rename(repo.name, branch.get.path, name.get.toString());
		sync.request(repo.name);
		logInfo("%s renamed branch %s of %s to %s", viewer.account.get.name, branch.get.path, repo.name,
			name.get.toString());
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "settings") ~ "?saved=1");
	}

	/// Delete a branch, or show the settings again.
	void deleteBranch(ref HTTPRequest req)
	{
		Repository repo;
		Hold hold;
		Viewer viewer = takeManaged(req, Use.edit, null, repo, hold);
		scope(exit) hold.release();
		Form form = Form.parse(req.payload);
		Nullable!Ref branch = findBranch(repo, form.get("branch"));
		string error;
		if (branch.isNull)
			error = BRANCH_MISSING;
		else if (branch.get.path == repo.currentBranch())
			error = "The default branch cannot be deleted. Choose another one first.";
		else if (protections.list(repo).canFind(branch.get.path))
			error = "The branch is protected. Stop protecting it first.";
		else if (repo.isCheckedOut(branch.get.path))
			error = "The branch is checked out on the server, so only git can delete it there.";
		else if (form.ticked("confirm") == false)
			error = "Tick the box to delete this branch.";
		else if (repo.deleteBranch(branch.get.path, branch.get.commit, viewer.account.get.name) == false)
			error = "The branch just changed, try again.";
		if (error)
		{
			putSettings(req, viewer, repo, currentSettings(repo), error);
			return;
		}
		protections.forget(repo.name, branch.get.path);
		// The commit is all it takes to bring it back
		logInfo("%s deleted branch %s of %s, which was at %s", viewer.account.get.name, branch.get.path, repo.name,
			branch.get.commit.toString());
		req.redirect(HTTPStatus.seeOther, pageUrl(repo, "settings") ~ "?saved=1");
	}

	/// Rename the repository, or show the settings again.
	void renameRepository(ref HTTPRequest req)
	{
		import std.path : dirName;
		import std.string : strip;

		Repository repo;
		Viewer viewer = requireManager(req, repo);
		string entered = Form.parse(req.payload).get("name").strip;
		Nullable!RepositoryName name = RepositoryName.parse(entered);
		if (name.isNull)
		{
			Settings settings = currentSettings(repo);
			settings.name = entered;
			putSettings(req, viewer, repo, settings, NAME_RULE);
			return;
		}
		Hold hold;
		viewer = takeManaged(req, Use.own, dirName(repo.name) ~ "/" ~ entered, repo, hold);
		scope(exit) hold.release();
		Settings settings = currentSettings(repo);
		string current = settings.name;
		settings.name = entered;
		Nullable!Repository renamed = store.ownedBy(finder.owner(req).get)
			.rename(current, name.get, &accounts.renameRepository);
		if (renamed.isNull)
		{
			putSettings(req, viewer, repo, settings, "This name is already taken.");
			return;
		}
		logInfo("%s renamed repository %s to %s", viewer.account.get.name, repo.name, renamed.get.name);
		req.redirect(HTTPStatus.seeOther, pageUrl(renamed.get, "settings") ~ "?saved=1");
	}

	/// Move the repository to the trash, or show the settings again.
	void deleteRepository(ref HTTPRequest req)
	{
		Repository repo;
		Hold hold;
		Viewer viewer = takeManaged(req, Use.own, null, repo, hold);
		scope(exit) hold.release();
		if (Form.parse(req.payload).ticked("confirm") == false)
		{
			putSettings(req, viewer, repo, currentSettings(repo), "Tick the box to delete this repository.");
			return;
		}
		string path = store.trash(repo);
		accounts.removeRepository(repo.name);
		logInfo("%s deleted repository %s, now in %s", viewer.account.get.name, repo.name, path);
		req.redirect(HTTPStatus.seeOther, "/repos/" ~ encodeUrl(finder.owner(req).get.name));
	}

	/// Reply with the forms to manage the repository, filled with settings.
	void putSettings(ref HTTPRequest req, ref const Viewer viewer, ref const Repository repo,
		Settings settings, string error)
	{
		string url = pageUrl(repo, "settings");
		Html html = startPage(viewer, accounts, limits, repo, Tab.settings, null);
		putNotices(html, error, error is null && req.query("saved") ? "Saved." : null);
		html.putf!(`<div class="panel"><h1 class="panel-title">Access</h1>`~
			`<form class="panel-body form" method="post" action="%s">`)(url);
		putPublicField(html, settings.everyone);
		html.put(`<fieldset><legend>Users</legend>`);
		foreach (ref Account user; accounts.list())
			if (Access *given = user.id in settings.members)
			{
				html.put(`<label class="access">`);
				putAccess(html, accessField(user.id), *given);
				html.putf!` %s</label>`(user.name);
			}
		html.put(`<div class="access">`);
		putAccess(html, "access", settings.access);
		html.putf!(`<input name="name" value="%s" maxlength="40" placeholder="Add a user" aria-label="Add a user" `~
			`autocomplete="off" autocapitalize="none" spellcheck="false"></div>`~
			`<p class="muted">The owner and admins can do everything.</p>`~
			`</fieldset><button class="button">Save</button></form></div>`)(settings.added);
		html.putf!(`<div class="panel"><h2 class="panel-title">Description</h2>`~
			`<form class="panel-body form" method="post" action="%s/description">`~
			`<label>Description<input name="description" value="%s" maxlength="%d"></label>`~
			`<button class="button">Save</button></form></div>`)(
			url, settings.description, Description.LENGTH_MAX);
		html.putf!(`<div class="panel"><h2 class="panel-title">Issues</h2>`~
			`<form class="panel-body form" method="post" action="%s/issues">`~
			`<label class="check"><input type="checkbox" name="issues"%s> Keep track of issues here</label>`~
			`<p class="muted">Turning this off hides the issues without deleting them.</p>`~
			`<button class="button">Save</button></form></div>`)(url, settings.issues ? " checked" : "");
		putBranches(html, repo, protections.list(repo), settings);
		html.putf!(`<div class="panel"><h2 class="panel-title">Rename</h2>`~
			`<form class="panel-body form" method="post" action="%s/rename">`~
			`<label>Name<input name="name" value="%s" maxlength="100" autocomplete="off"`~
			` autocapitalize="none" spellcheck="false" required></label>`~
			`<p class="muted">Links and clones using the old name stop working.</p>`~
			`<button class="button">Rename repository</button></form></div>`)(url, settings.name);
		html.putf!(`<div class="panel"><h2 class="panel-title">Delete</h2>`~
			`<form class="panel-body form" method="post" action="%s/delete">`~
			`<label class="check"><input type="checkbox" name="confirm" required> Delete this repository</label>`~
			`<p class="muted">Only someone with access to the files of this server can bring it back, `~
			`within %d days.</p>`~
			`<button class="button">Delete repository</button></form></div></main>`)(url, TRASH_DAYS);
		replyPage(req, viewer, repo.name ~ " settings", html, error ? HTTPStatus.badRequest : HTTPStatus.ok);
	}

	/// Write the forms to manage the branches of the repository, of which some are guarded.
	static void putBranches(ref Html html, ref const Repository repo, string[] guarded, Settings settings)
	{
		string url = pageUrl(repo, "settings/branches");
		string current = repo.currentBranch();
		Ref[] branches, others, loose;
		foreach (ref Ref item; repo.refs())
			if (item.kind == Ref.Kind.branch)
			{
				branches ~= item;
				if (item.path != current)
					others ~= item;
				if (guarded.canFind(item.path) == false)
					loose ~= item;
			}
		html.put(`<div class="panel" id="branches"><h2 class="panel-title">Branches</h2>`);
		if (branches.length == 0)
		{
			html.putf!`<p class="panel-body">None yet. The default is going to be %s.</p></div>`(repo.headName());
			return;
		}

		html.putf!(`<form class="panel-body form" method="post" action="%s/default">`~
			`<label>Default branch <select name="branch" required>`)(url);
		if (others.length == branches.length)
			html.putf!`<option value="" selected>%s (does not exist)</option>`(repo.headName());
		putBranchOptions(html, branches, null, null, current);
		html.put(`</select></label><p class="muted">Shown first, and what clones start with.</p>`~
			`<button class="button">Save</button></form>`);

		if (guarded.length)
		{
			html.put(`<div class="scroll"><table class="list"><thead><tr><th>Protected branch</th><th></th></tr>`~
				`</thead><tbody>`);
			foreach (string branch; guarded)
				html.putf!(`<tr><td>%s</td><td><form method="post" action="%s/unprotect">`~
					`<input type="hidden" name="branch" value="%s">`~
					`<button class="button">Stop protecting</button></form></td></tr>`)(branch, url, branch);
			html.put(`</tbody></table></div>`);
		}
		if (loose.length)
		{
			html.putf!(`<form class="panel-body form" method="post" action="%s/protect">`~
				`<label>Protect branch <select name="branch" required><option value="">Choose one</option>`)(url);
			putBranchOptions(html, loose, null, null, null);
			html.put(`</select></label>`~
				`<p class="muted">Nobody can delete it, or rewrite its history with a force push.</p>`~
				`<button class="button">Protect branch</button></form>`);
		}

		html.putf!(`<form class="panel-body form" method="post" action="%s/rename">`~
			`<label>Rename branch <select name="branch" required><option value="">Choose one</option>`)(url);
		putBranchOptions(html, branches, null, null, settings.branch);
		html.putf!(`</select></label><label>New name<input name="name" value="%s" maxlength="100" autocomplete="off"`~
			` autocapitalize="none" spellcheck="false" required></label>`~
			`<p class="muted">Pull requests follow, but clones keep using the old name.</p>`~
			`<button class="button">Rename branch</button></form>`)(settings.branchName);

		if (others.length)
		{
			html.putf!(`<form class="panel-body form" method="post" action="%s/delete">`~
				`<label>Delete branch <select name="branch" required><option value="">Choose one</option>`)(url);
			putBranchOptions(html, others, null, null, null);
			html.put(`</select></label>`~
				`<label class="check"><input type="checkbox" name="confirm" required> Delete this branch</label>`~
				`<p class="muted">Changes that are nowhere else are lost. Pull requests into it cannot be merged.</p>`~
				`<button class="button">Delete branch</button></form>`);
		}
		html.put(`</div>`);
	}

	/// Viewer, who has to be the owner or an admin, and the repository named in the URL.
	Viewer requireManager(ref HTTPRequest req, out Repository repo)
	{
		Viewer viewer = requireLogin(req, accounts);
		repo = finder.find(req, viewer);
		if (viewer.manages(repo.name) == false)
			throw new HTTPServerException(HTTPStatus.forbidden, "Only for the owner and admins");
		return viewer;
	}

	/// Same as requireManager, taking the repository until hold is released, along
	/// with the one called other unless null.
	Viewer takeManaged(ref HTTPRequest req, Use use, string other, out Repository repo, out Hold hold)
	{
		requireManager(req, repo);
		hold = other ? locks.take(use, repo.name, other) : locks.take(use, repo.name);
		scope(failure) hold.release();
		// It could be gone after waiting
		return requireManager(req, repo);
	}

	/// Get who asks by the login sent along, or a visitor if there is none, and the most that
	/// this login can do with any repository. False if it is wrong.
	bool identifyLogin(ref HTTPRequest req, out Viewer viewer, out Access most)
	{
		viewer = Viewer(accounts !is null);
		most = Access.write;
		string credentials = req.header("Authorization");
		if (accounts is null || credentials is null)
			return true;
		Login login = parseLogin(credentials);
		Nullable!AccessToken token = AccessToken.parse(login.password);
		if (token.isNull)
			viewer.account = accounts.authenticate(login.name, login.password);
		else
			viewer.account = accounts.authenticate(login.name, token.get, most);
		return viewer.account.isNull == false;
	}

	/// Get the repository named in the URL for a feed reader, which has a session or sends its
	/// login along. False if it was asked to log in instead.
	bool findForReader(ref HTTPRequest req, out Repository repo)
	{
		Viewer viewer = identify(req, accounts);
		Access most;
		if (viewer.account.isNull && identifyLogin(req, viewer, most) == false)
		{
			replyChallenge(req);
			return false;
		}
		if (viewer.account.isNull)
			limits.count(req);
		try
			repo = finder.find(req, viewer);
		catch (LoginRequired)
		{
			replyChallenge(req);
			return false;
		}
		return true;
	}

	/// Get the repository named in the URL for git, which sends its login along,
	/// and the name of the account, null for visitors. False if git was answered
	/// instead, because it has to log in or cannot use service.
	bool findForGit(ref HTTPRequest req, Service service, out Repository repo, out string user)
	{
		Viewer viewer;
		Access most;
		if (identifyLogin(req, viewer, most) == false)
		{
			replyChallenge(req);
			return false;
		}
		if (viewer.account.isNull == false)
			user = viewer.account.get.name;
		try
			repo = finder.find(req, viewer);
		catch (LoginRequired)
		{
			replyChallenge(req);
			return false;
		}
		if (service == Service.fetch)
			return true;

		if (accounts is null)
			replyRefusal(req, "This server is only for browsing. Pushing needs one using --data DIR.");
		else if (viewer.account.isNull)
			replyChallenge(req);
		else if (accounts.access(viewer.account, repo.name) < Access.write)
			replyRefusal(req, "You can read this repository, but not push to it.");
		else if (most < Access.write)
			replyRefusal(req, "This access token can only read. Pushing needs one that can push.");
		else
			return true;
		return false;
	}
}

private:

/// Write the fields for the name and description of a new repository.
void putNameFields(ref Html html, string name, string description)
{
	html.putf!(`<label>Name<input name="name" value="%s" maxlength="100" autocomplete="off"`~
		` autocapitalize="none" spellcheck="false" required autofocus></label>`~
		`<label>Description<input name="description" value="%s" maxlength="%d"></label>`)(
		name, description, Description.LENGTH_MAX);
}

/// Write the box to let everyone read a repository.
void putPublicField(ref Html html, bool everyone)
{
	html.put(everyone ? `<label class="check"><input type="checkbox" name="public" checked>` :
		`<label class="check"><input type="checkbox" name="public">`);
	html.put(` Everyone can read, also without an account</label>`);
}

/// Branch at path, or null if there is no such one.
Nullable!Ref findBranch(ref const Repository repo, string path)
{
	foreach (ref Ref item; repo.refs())
		if (item.kind == Ref.Kind.branch && item.path == path)
			return Nullable!Ref(item);
	return Nullable!Ref();
}

/// Form field for what the account called id can do.
string accessField(long id)
{
	return text("access-", id);
}

/// Write a list to choose an access level from.
void putAccess(ref Html html, string field, Access current)
{
	html.putf!`<select name="%s" aria-label="Access">`(field);
	foreach (Access access; [EnumMembers!Access])
		if (access == current)
			html.putf!`<option value="%s" selected>%s</option>`(access.to!string, accessLabel(access));
		else
			html.putf!`<option value="%s">%s</option>`(access.to!string, accessLabel(access));
	html.put(`</select>`);
}

/// Name of an access level, for display.
string accessLabel(Access access)
{
	final switch (access)
	{
	case Access.none:  return "None";
	case Access.read:  return "Read";
	case Access.write: return "Read and push";
	}
}

/// Access level from a form. Throws a 400 if there is no such one.
Access parseAccess(string name)
{
	try
		return name.to!Access;
	catch (ConvException)
		throw new HTTPServerException(HTTPStatus.badRequest, "Bad access level");
}
