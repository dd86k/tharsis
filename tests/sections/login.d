/// Logging in and out.
module sections.login;

import std.ascii : isHexDigit;
import std.format : format;
import std.string : indexOf, lineSplitter;
import harness;

///
void testLogin()
{
	serveForge();
	string form = url ~ "/login";
	string account = url ~ "/account";
	string right = "name=alice&password=password1";
	same("wrong password", status(VISITOR, "-d", "name=alice&password=password2", form), "403");
	same("unknown user", status(VISITOR, "-d", "name=nobody&password=password1", form), "403");
	same("no fields", status(VISITOR, "-d", "x=y", form), "403");
	same("log in from elsewhere", status(VISITOR, "-H", "Origin: http://evil", "-d", right, form), "403");
	string content = page(VISITOR, "-d", "name=%3Cb%3E&password=secret-one&next=/repos/x", form);
	has("refill login", content, `name="name" value="&lt;b&gt;"`);
	has("refill login", content, `name="next" value="/repos/x"`);
	lacks("refill login", content, "secret-one");
	same("log in for a page", status(VISITOR, "-d", "name=ALICE&password=password1&next=/repos/x", form),
		format("303 %s/repos/x", url));
	foreach (string next; ["//evil", "http://evil", `/\evil`, ""])
		same(format("log in for '%s'", next),
			status(VISITOR, "-d", right, "--data-urlencode", "next=" ~ next, form), format("303 %s/repos", url));
	same("log in again", status("alice", form ~ "?next=/account"), "303 " ~ account);
	string cookie = sessionCookie("-d", right, form);
	has("cookie", cookie, "HttpOnly");
	has("cookie", cookie, "SameSite=Lax");
	lacks("cookie", cookie, "Secure");
	has("cookie over HTTPS", sessionCookie("-H", "X-Forwarded-Proto: https", "-d", right, form), "Secure");

	login("alice", "password1", "second");
	string logout = url ~ "/logout";
	string loggedOut = format("303 %s/login?next=/account", url);
	has("menu", page("second", url ~ "/repos"), `action="/logout"`);
	same("log out using a link", status("second", logout)[0 .. 1], "4");
	same("log out from elsewhere", status("second", "-H", "Origin: http://evil", "-d", "", logout), "403");
	same("still logged in", status("second", account), "200");
	same("log out", status("second", "-d", "", logout), format("303 %s/repos", url));
	// With the same cookie as before
	same("logged out", status("second", account), loggedOut);
	same("other session", status("alice", account), "200");
	same("log out as visitor", status(VISITOR, "-d", "", logout), format("303 %s/repos", url));
}

/// Header of the answer to a request that sets a session, or empty.
private string sessionCookie(string[] options...)
{
	enum NAME = "tharsis_session=";
	foreach (string line; page(VISITOR, ["-D", "-", "-o", NULL_FILE] ~ options).lineSplitter)
	{
		ptrdiff_t at = line.indexOf(NAME);
		if (at >= 0 && at + NAME.length < line.length && isHexDigit(line[at + NAME.length]))
			return line;
	}
	return "";
}
