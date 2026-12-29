/// Server setup, home page, assets, and error pages.
module tharsis.site;

import std.conv : text;
import std.functional : toDelegate;
import std.typecons : Nullable;
import ddhttpd;
import ddlogger;
import tharsis.account_pages : AccountPages;
import tharsis.accounts : AccountStore, TooManyAttempts;
import tharsis.cleanup : Cleaner;
import tharsis.copies : Copies, CopyRunning;
import tharsis.dashboard : Dashboard;
import tharsis.database : Storage;
import tharsis.finder : RepositoryFinder;
import tharsis.forge : Forge;
import tharsis.html : encodeUrl, Html, renderPage;
import tharsis.issue_pages : IssuePages;
import tharsis.issues : IssueStore;
import tharsis.limits : LimitRules, VisitorLimited, VisitorLimits;
import tharsis.locks : RepositoryBusy, RepositoryLocks;
import tharsis.pull_pages : PullPages;
import tharsis.protection : Protections;
import tharsis.pull_sync : PullSync;
import tharsis.pulls : PullStore;
import tharsis.pushes : Pushes;
import tharsis.references : References;
import tharsis.release_pages : ReleasePages;
import tharsis.releases : ReleaseStore;
import tharsis.ssh;
import tharsis.store : RepositoryStore;
import tharsis.web : LoginRequired, renderHome, Viewer, WebUrl;

/// Content-Type for pages.
private enum HTML = "text/html; charset=utf-8";

/// Biggest form accepted from visitors, which is held in memory.
private enum VISITOR_FORM_LIMIT = 64 * 1024;

/// Home page without accounts, rendered at compile time.
private immutable string HOME = renderHome(Viewer.init);
/// Stylesheet for all pages.
private immutable string STYLE = import("style.css");
/// Logo, also used as the favicon.
private immutable string LOGO = import("logo.svg");
/// Icons for directory entries, by TreeEntry.Kind name.
private immutable string ICONS = import("icons.svg");
/// What crawlers should leave alone.
private immutable string ROBOTS = import("robots.txt");

/// Create the server with all routes set, not started. With accounts, kept in
/// storage, store has a folder of repositories for each. Without, both are null, and
/// it is only for browsing. Pushes have up to pushLimit bytes, and a hook in the folder
/// called data. Uploads to releases have up to uploadLimit bytes. Repositories with
/// accounts get cleaned up, and their trash emptied, if cleanup is set. Visitors
/// without an account have the limits of rules. With sshUrl, accounts can also use SSH,
/// through a socket in that folder, and get links to webUrl unless null.
HTTPServer createServer(RepositoryStore store, Storage storage, AccountStore accounts, size_t pushLimit,
	size_t uploadLimit, bool cleanup, LimitRules rules, Nullable!SshUrl sshUrl, Nullable!WebUrl webUrl, string data)
{
	// Forge accepts more from accounts, and from git
	HTTPServer server = new HTTPServer().onError(toDelegate(&replyError)).maxUploadSize(VISITOR_FORM_LIMIT);
	addStatic(server, "/style.css", STYLE, "text/css; charset=utf-8");
	addStatic(server, "/logo.svg", LOGO, "image/svg+xml");
	addStatic(server, "/icons.svg", ICONS, "image/svg+xml");
	addStatic(server, "/robots.txt", ROBOTS, "text/plain; charset=utf-8");
	RepositoryLocks locks = new RepositoryLocks();
	Copies copies = new Copies();
	RepositoryFinder finder = new RepositoryFinder(store, accounts, copies);
	VisitorLimits limits = new VisitorLimits(rules, accounts);
	PullStore pulls;
	PullSync sync;
	Pushes pushes;
	Protections protections;
	ReleaseStore releases;
	ReleasePages releasePages;
	References references;
	if (accounts)
	{
		protections = new Protections(storage, accounts, data);
		pulls = new PullStore(storage, accounts);
		IssueStore issues = new IssueStore(storage, accounts);
		references = new References(accounts, issues, pulls);
		sync = new PullSync(pulls, finder, locks);
		pushes = new Pushes(accounts, finder, pulls, sync, protections);
		new AccountPages(accounts, store, locks, sshUrl.isNull == false).addRoutes(server);
		new PullPages(pulls, accounts, finder, locks, sync, protections, references, limits).addRoutes(server);
		releases = new ReleaseStore(storage, accounts);
		releasePages = new ReleasePages(releases, accounts, store, finder, locks, references, limits,
			uploadLimit);
		releasePages.addRoutes(server);
		new IssuePages(issues, accounts, finder, locks, references, limits).addRoutes(server);
		new Dashboard(store, accounts, finder, pulls, issues).addRoutes(server);
		if (cleanup)
			new Cleaner(store, finder, pulls, locks);
		version (Posix)
			if (sshUrl.isNull == false)
				new SshServer(data, accounts, finder, locks, pushes, pushLimit,
					webUrl.isNull ? null : webUrl.get.toString());
	}
	else
	{
		addStatic(server, "/", HOME, HTML);
		addStatic(server, "/about", HOME, HTML);
	}
	new Forge(store, accounts, finder, locks, copies, pulls, sync, pushes, protections, limits, releases,
		releasePages, references, pushLimit, sshUrl).addRoutes(server);
	return server;
}

/// Route GET and HEAD requests for path to embedded data.
private void addStatic(HTTPServer server, string path, string data, string type)
{
	void handler(ref HTTPRequest req)
	{
		req.reply(HTTPStatus.ok, HTTPReply.staticBuffer(data), type);
	}
	server.get(path, &handler).head(path, &handler);
}

/// Answer ex with an error page. Details of unexpected exceptions are only logged.
private void replyError(ref HTTPRequest req, Exception ex)
{
	if (LoginRequired login = cast(LoginRequired)ex)
	{
		req.redirect(HTTPStatus.seeOther, "/login?next=" ~ encodeUrl(login.next));
		return;
	}
	if (CopyRunning copy = cast(CopyRunning)ex)
	{
		req.addHeader("Refresh", "2");
		req.addHeader("Retry-After", "2");
		string waiting = renderMessage("Copying " ~ copy.name, "It will show up here once it is done.");
		req.reply(HTTPStatus.serviceUnavailable, HTTPReply.copyBuffer(waiting), HTML);
		return;
	}
	if (VisitorLimited limited = cast(VisitorLimited)ex)
	{
		string waiting = renderMessage("429 Too many requests", limited.msg);
		req.reply(HTTPStatus.tooManyRequests, HTTPReply.copyBuffer(waiting), HTML);
		return;
	}
	int status = HTTPStatus.internalServerError;
	string message = "Internal Server Error";
	if (HTTPServerException hex = cast(HTTPServerException)ex)
	{
		status = hex.status;
		message = hex.msg;
	}
	else if (cast(TooManyAttempts)ex)
	{
		status = HTTPStatus.tooManyRequests;
		message = ex.msg;
	}
	else if (cast(RepositoryBusy)ex)
	{
		status = HTTPStatus.conflict;
		message = ex.msg;
	}
	else
		logError("%s %s: %s", req.method, req.path, ex.msg);

	string page = renderError(status, message);
	req.reply(status, HTTPReply.copyBuffer(page), HTML);
}

/// Error page for status.
private string renderError(int status, string message)
{
	return renderMessage(text(status, " ", message), null);
}

/// Page with only a title, and a line of text unless null.
private string renderMessage(string title, string line)
{
	Html html;
	html.putf!`<main class="container"><section><div class="page-header"><h1>%s</h1>`(title);
	if (line)
		html.putf!`<p>%s</p>`(line);
	html.put(`<p><a href="/repos">Back to the repositories</a></p></div></section></main>`);
	return renderPage(title, import("home-menu.html"), html.data);
}

unittest
{
	import std.algorithm.searching : canFind;

	assert(HOME.canFind("<title>Tharsis</title>"));
	assert(HOME.canFind("{{") == false);

	string page = renderError(404, "<b>");
	assert(page.canFind("404 &lt;b&gt;"));
	assert(page.canFind("<b>") == false);
}
