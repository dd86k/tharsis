/// Managing accounts.
module sections.accounts;

import std.array : replicate;
import std.format : format;
import harness;

///
void testAccounts()
{
	serveForge();
	string local = makeLocal();
	string users = url ~ "/users";
	string dave = users ~ "/dave";
	string saved = format("303 %s?saved=1", dave);
	foreach (string path; ["users", "users/alice"])
	{
		same(path ~ " as visitor", status(VISITOR, url ~ "/" ~ path), format("303 %s/login?next=/%s", url, path));
		same(path ~ " as user", status("Bob", url ~ "/" ~ path), "403");
		same(path ~ " as admin", status("root", url ~ "/" ~ path), "200");
	}
	string form = "name=dave&password=password2&admin=on&active=on&confirm=on";
	foreach (string action; ["", "/alice", "/alice/password", "/alice/delete"])
	{
		same(format("users%s by visitor", action), status(VISITOR, "-d", form, users ~ action),
			format("303 %s/login?next=/repos", url));
		same(format("users%s by user", action), status("Bob", "-d", form, users ~ action), "403");
		same(format("users%s from elsewhere", action),
			status("root", "-H", "Origin: http://evil", "-d", form, users ~ action), "403");
	}
	same("nothing changed", status("alice", users), "403");
	same("unknown account", status("root", users ~ "/nobody"), "404");
	same("change unknown account", status("root", "-d", "active=on", users ~ "/nobody"), "404");
	lacks("menu as user", page("Bob", url ~ "/repos"), `href="/users"`);
	has("menu as admin", page("root", url ~ "/repos"), `href="/users"`);

	foreach (string name; ["", "-a", "a/b", "a b", "<b>", "ALICE", "0".replicate(41)])
		same(format("create '%s'", name),
			status("root", "--data-urlencode", "name=" ~ name, "-d", "password=password1", users), "400");
	same("create with a short password", status("root", "-d", "name=dave&password=short", users), "400");
	same("create", status("root", "-d", "name=dave&password=password1", users), "303 " ~ users);
	same("created", login("dave"), "303");
	same("created user", status("dave", users), "403");
	same("create admin", status("root", "-d", "name=erin&password=password1&admin=on", users), "303 " ~ users);
	same("created admin", login("erin"), "303");
	same("created admin can manage", status("erin", users), "200");

	// An admin has to remain
	same("own page", status("root", users ~ "/root"), "200");
	foreach (string action; ["", "/password", "/delete"])
		same("own account" ~ action,
			status("root", "-d", "password=password2&confirm=on", users ~ "/root" ~ action), "400");
	same("still admin", status("root", users), "200");

	same("make admin", status("root", "-d", "admin=on&active=on", dave), saved);
	same("made admin", status("dave", users), "200");
	same("make user", status("root", "-d", "active=on", dave), saved);
	same("made user", status("dave", users), "403");

	string account = url ~ "/account";
	string loggedOut = format("303 %s/login?next=/account", url);
	create("dave", "work", "public=on");
	ok("push while active", "git", "-C", local, "push", "-q", remote("dave", "dave/work"), "HEAD:main");
	same("disable", status("root", "-d", "x=y", dave), saved);
	has("disabled in list", page("root", users), "Disabled");
	same("session while disabled", status("dave", account), loggedOut);
	same("log in while disabled", login("dave", "password1", "second"), "403");
	refused("push while disabled", "Authentication failed",
		"git", "-C", local, "push", remote("dave", "dave/work"), "HEAD:disabled");
	same("public work remains", status(VISITOR, url ~ "/repos/dave/work"), "200");
	same("enable", status("root", "-d", "active=on", dave), saved);
	lacks("enabled in list", page("root", users), "Disabled");
	same("session from before", status("dave", account), loggedOut);
	same("log in once enabled", login("dave"), "303");

	same("reset to a short password", status("root", "-d", "password=short", dave ~ "/password"), "400");
	same("session remains", status("dave", account), "200");
	same("reset password", status("root", "-d", "password=password3", dave ~ "/password"), saved);
	same("session after reset", status("dave", account), loggedOut);
	same("password before reset", login("dave"), "403");
	same("password after reset", login("dave", "password3"), "303");
}
