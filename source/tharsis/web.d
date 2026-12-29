/// What pages have in common: who is asking, forms, and replies.
module tharsis.web;

import std.string : representation;
import std.typecons : Nullable, nullable;
import ddhttpd;
import tharsis.accounts : Account, AccountStore, SESSION_SECONDS;
import tharsis.html : decodeUrl, encodeUrl, Html, renderPage;

/// Cookie holding the secret of a session.
private enum SESSION_COOKIE = "tharsis_session";

/// Biggest form accepted from an account.
enum FORM_LIMIT = 1024 * 1024;

/// Who is looking at a page.
struct Viewer
{
	/// False when browsing a folder, where there is nobody to log in as.
	bool accounts;
	/// Null for visitors.
	Nullable!Account account;

	/// True if they can manage accounts and all repositories.
	bool admin() const
	{
		return account.isNull == false && account.get.admin;
	}

	/// True if they can decide who uses the repository.
	bool manages(string repository) const
	{
		return admin || (account.isNull == false && account.get.owns(repository));
	}
}

/// Thrown when a page needs an account. Answered with the login page.
class LoginRequired : Exception
{
	/// Where to go once logged in.
	string next;

	///
	this(ref HTTPRequest req, string file = __FILE__, size_t line = __LINE__)
	{
		next = "/repos";
		if (req.method == "GET")
		{
			next = encodeUrl(req.path);
			char separator = '?';
			foreach (string key; ["at", "path", "page", "from", "into", "state", "on", "q", "case", "tag", "format"])
				if (string value = req.query(key))
				{
					next ~= separator ~ key ~ "=" ~ encodeUrl(value);
					separator = '&';
				}
		}
		super("Login required", file, line);
	}
}

/// Viewer by the session of a request. accounts is null when browsing a folder.
Viewer identify(ref HTTPRequest req, AccountStore accounts)
{
	Viewer viewer;
	if (accounts is null)
		return viewer;
	viewer.accounts = true;
	if (string secret = cookie(req.header("Cookie"), SESSION_COOKIE))
		viewer.account = accounts.session(secret);
	return viewer;
}

/// Viewer, sent to log in if they have not.
Viewer requireLogin(ref HTTPRequest req, AccountStore accounts)
{
	Viewer viewer = identify(req, accounts);
	if (viewer.account.isNull)
		throw new LoginRequired(req);
	return viewer;
}

/// Viewer, who has to be an admin.
Viewer requireAdmin(ref HTTPRequest req, AccountStore accounts)
{
	Viewer viewer = requireLogin(req, accounts);
	if (viewer.admin == false)
		throw new HTTPServerException(HTTPStatus.forbidden, "Only for admins");
	return viewer;
}

/// Log the client in as account.
void startSession(ref HTTPRequest req, AccountStore accounts, ref const Account account)
{
	import std.conv : text;
	req.addHeader("Set-Cookie", text(SESSION_COOKIE, "=", accounts.startSession(account.id),
		"; Path=/; HttpOnly; SameSite=Lax; Max-Age=", SESSION_SECONDS, isHttps(req) ? "; Secure" : ""));
}

/// Log the client out.
void endSession(ref HTTPRequest req, AccountStore accounts)
{
	if (string secret = cookie(req.header("Cookie"), SESSION_COOKIE))
		accounts.endSession(secret);
	req.addHeader("Set-Cookie", SESSION_COOKIE ~ "=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0");
}

/// Handler refusing forms sent by other sites, which would act as the viewer.
RequestHandler formHandler(RequestHandler handler)
{
	return (ref HTTPRequest req)
	{
		requireSameOrigin(req);
		handler(req);
	};
}

/// Throw a 403 if a form was sent by another site.
void requireSameOrigin(ref HTTPRequest req)
{
	if (isSameOrigin(req.header("Sec-Fetch-Site"), req.header("Origin"), req.header("Host")) == false)
		throw new HTTPServerException(HTTPStatus.forbidden, "Form sent from another site");
}

/// Fields of a submitted form.
struct Form
{
	private string[][string] fields;

	/// Fields from an URL-encoded body.
	static Form parse(const(ubyte)[] payload)
	{
		import std.algorithm.iteration : splitter;
		import std.array : replace;
		import std.string : indexOf;

		Form form;
		foreach (string field; (cast(const(char)[])payload).idup.splitter('&'))
		{
			ptrdiff_t equal = field.indexOf('=');
			if (equal < 0)
				continue;
			field = field.replace("+", " ");
			form.fields[decodeUrl(field[0 .. equal])] ~= decodeUrl(field[equal + 1 .. $]);
		}
		return form;
	}

	/// First value of a field, or null.
	string get(string name) const
	{
		const(string)[] values = all(name);
		return values.length ? values[0] : null;
	}

	/// All values of a field.
	const(string)[] all(string name) const
	{
		const(string[]) *values = name in fields;
		return values ? *values : null;
	}

	/// True if a checkbox was ticked.
	bool ticked(string name) const { return all(name).length != 0; }
}
unittest
{
	Form form = Form.parse(cast(const(ubyte)[])"a=1+2&b=%26%3d%2B&a=3&c=&d");
	assert(form.get("a") == "1 2");
	assert(form.all("a") == ["1 2", "3"]);
	assert(form.get("b") == "&=+");
	assert(form.ticked("c") && form.ticked("d") == false);
	assert(Form.parse(null).get("a") is null);
}

/// Path on this site from text, or the first page if it could lead elsewhere.
string localPath(string text)
{
	import std.algorithm.searching : startsWith;
	if (text.startsWith("/") == false || text.startsWith("//"))
		return "/";
	// Browsers read backslashes as slashes
	foreach (char c; text)
		if (c <= ' ' || c >= 0x7f || c == '\\')
			return "/";
	return text;
}
unittest
{
	assert(localPath("/repos/a?at=b") == "/repos/a?at=b");
	foreach (string bad; [null, "", "//evil", `/\evil`, "http://evil", "/a\r\nb", "/\t/evil"])
		assert(localPath(bad) == "/", bad);
}

/// Address of the pages, like "https://example.org:8080". Safe to paste in a shell.
struct WebUrl
{
	private string base;

	/// Address from text, or null if it is not one, or if it has more than a scheme and host.
	static Nullable!WebUrl parse(string text)
	{
		import std.algorithm.searching : canFind, endsWith, startsWith;
		import std.ascii : isAlphaNum;
		if (text.endsWith("/"))
			text = text[0 .. $ - 1];
		foreach (string scheme; ["https://", "http://"])
		{
			if (text.startsWith(scheme) == false || text.length == scheme.length)
				continue;
			foreach (char c; text[scheme.length .. $])
				if (isAlphaNum(c) == false && "-._:[]".canFind(c) == false)
					return Nullable!WebUrl();
			return Nullable!WebUrl(WebUrl(text));
		}
		return Nullable!WebUrl();
	}

	///
	string toString() const { return base; }
}
unittest
{
	assert(WebUrl.parse("https://git.example.org").get.toString() == "https://git.example.org");
	assert(WebUrl.parse("http://[::1]:8080/").get.toString() == "http://[::1]:8080");
	foreach (string bad; [null, "", "example.org", "https://", "https:///", "ssh://a", "https://a/b", "https://a b",
		"https://a;b", "https://u@a"])
		assert(WebUrl.parse(bad).isNull, bad);
}

/// Scheme and host the visitor used, or null if it did not tell.
string siteUrl(ref HTTPRequest req)
{
	Nullable!WebUrl found = WebUrl.parse((isHttps(req) ? "https://" : "http://") ~ req.header("Host"));
	return found.isNull ? null : found.get.toString();
}

/// Write an error and a message, if any.
void putNotices(ref Html html, string error, string message)
{
	if (error)
		html.putf!`<p class="notice error" role="alert">%s</p>`(error);
	if (message)
		html.putf!`<p class="notice" role="status">%s</p>`(message);
}

/// Send a page with the menu, and more markup for its head element unless null.
void replyPage(ref HTTPRequest req, ref const Viewer viewer, string title, ref Html html,
	int status = HTTPStatus.ok, string head = null)
{
	string page = renderPage(title ~ TITLE_END, renderMenu(viewer), html.data, head);
	addPageHeaders(req);
	req.reply(status, HTTPReply.copyBuffer(page), "text/html; charset=utf-8");
}

/// Send a page with the menu once its content is there, without keeping others waiting.
/// Calls content for it many times a second, which gives null until then. Calls done at
/// the end, even if the client left or this fails.
void replyPageLater(ref HTTPRequest req, ref const Viewer viewer, string title, string delegate() content,
	void delegate() done)
{
	string menu;
	{
		scope(failure) done();
		menu = renderMenu(viewer);
	}
	string page;
	ptrdiff_t read(ubyte[] buffer)
	{
		import std.algorithm.comparison : min;
		if (page is null)
		{
			string markup = content();
			if (markup is null)
				return STREAM_WAIT;
			page = renderPage(title ~ TITLE_END, menu, markup);
		}
		size_t size = min(buffer.length, page.length);
		buffer[0 .. size] = page[0 .. size].representation;
		page = page[size .. $];
		return size;
	}
	addPageHeaders(req);
	req.replyStream(HTTPStatus.ok, &read, "text/html; charset=utf-8", -1, done);
}

/// Home page, with a menu of its own.
string renderHome(const Viewer viewer)
{
	return renderPage("Tharsis", import("home-menu.html") ~ renderSession(viewer), import("home.html"));
}

/// Send the home page.
void replyHome(ref HTTPRequest req, ref const Viewer viewer)
{
	addPageHeaders(req);
	req.reply(HTTPStatus.ok, HTTPReply.copyBuffer(renderHome(viewer)), "text/html; charset=utf-8");
}

private:

/// Added to the title of all pages.
enum TITLE_END = " - Tharsis";

/// Add the headers of all pages.
void addPageHeaders(ref HTTPRequest req)
{
	req.addHeader("Content-Security-Policy",
		"default-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'")
		.addHeader("Cache-Control", "private, no-cache");
}

/// True if a proxy does HTTPS for this server.
bool isHttps(ref HTTPRequest req)
{
	return req.header("X-Forwarded-Proto") == "https";
}

/// Menu for all pages but the home page.
string renderMenu(ref const Viewer viewer)
{
	Html html;
	html.put(`<li><a href="/repos">Repositories</a></li>`);
	if (viewer.admin)
		html.put(`<li><a href="/users">Users</a></li>`);
	html.put(`<li><a href="/about">About</a></li>`);
	return html.data ~ renderSession(viewer);
}

/// Menu items to log in or out, none when browsing a folder.
string renderSession(ref const Viewer viewer)
{
	Html html;
	if (viewer.accounts && viewer.account.isNull)
		html.put(`<li class="end"><a href="/login">Log in</a></li>`);
	else if (viewer.accounts)
		html.putf!(`<li class="end"><a href="/account">%s</a></li>`~
			`<li><form method="post" action="/logout"><button>Log out</button></form></li>`)(
			viewer.account.get.name);
	return html.data;
}

/// Value of a cookie, or null.
string cookie(string header, string name)
{
	import std.algorithm.iteration : splitter;
	import std.algorithm.searching : startsWith;
	import std.string : strip;
	foreach (string item; header.splitter(';'))
	{
		item = item.strip;
		if (item.startsWith(name) && item[name.length .. $].startsWith("="))
			return item[name.length + 1 .. $];
	}
	return null;
}
unittest
{
	assert(cookie("a=1; bc=2;b=3", "b") == "3");
	assert(cookie("a=1", "b") is null);
	assert(cookie(null, "b") is null);
}

/// True if a form came from this site, going by headers that pages cannot forge.
bool isSameOrigin(string fetchSite, string origin, string host)
{
	import std.algorithm.searching : findSplitAfter;
	if (fetchSite.length)
		return fetchSite == "same-origin" || fetchSite == "none";
	// Browsers always tell the origin of forms, so this is another program
	if (origin.length == 0)
		return true;
	return host.length && origin.findSplitAfter("://")[1] == host;
}
unittest
{
	assert(isSameOrigin("same-origin", "https://a", "b"));
	assert(isSameOrigin("cross-site", null, "a") == false);
	assert(isSameOrigin("same-site", "http://a", "a") == false);
	assert(isSameOrigin(null, "http://a:80", "a:80"));
	assert(isSameOrigin(null, "http://a:81", "a:80") == false);
	assert(isSameOrigin(null, "null", "a") == false);
	assert(isSameOrigin(null, "null", null) == false);
	assert(isSameOrigin(null, null, "a"));
}
