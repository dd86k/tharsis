/// Changing the own password.
module sections.password;

import std.file : copy;
import std.format : format;
import harness;

///
void testPassword()
{
	serveForge();
	string local = makeLocal();
	string account = url ~ "/account";
	string loggedOut = format("303 %s/login?next=/account", url);
	string change = "current=password1&password=password2&again=password2";
	create("carol", "notes");
	login("carol", "password1", "second");
	// The server remembers this login for a while
	ok("push before", "git", "-C", local, "push", "-q", remote("carol", "carol/notes"), "HEAD:main");
	same("change as visitor", status(VISITOR, "-d", change, account), format("303 %s/login?next=/repos", url));
	same("change from elsewhere", status("carol", "-H", "Origin: http://evil", "-d", change, account), "403");
	foreach (string form; [
		"current=password3&password=password2&again=password2",
		"password=password2&again=password2",
		"current=password1&password=password2&again=password3",
		"current=password1&password=password2",
		"current=password1&password=short&again=short",
		"current=password1&password=&again=",
	])
		same(format("change by '%s'", form), status("carol", "-d", form, account), "400");
	same("still the same", login("carol"), "303");
	copy(work ~ "/carol.cookies", work ~ "/before.cookies");
	same("change", status("carol", "-c", work ~ "/carol.cookies", "-d", change, account),
		format("303 %s?saved=1", account));
	has("changed", page("carol", account ~ "?saved=1"), "Password changed");
	same("session before changing", status("before", account), loggedOut);
	same("other session after changing", status("second", account), loggedOut);
	same("old password", login("carol", "password1", "second"), "403");
	same("new password", login("carol", "password2", "second"), "303");
	refused("push using the old password", "Authentication failed",
		"git", "-C", local, "push", remote("carol", "carol/notes"), "HEAD:old");
	ok("push using the new password",
		"git", "-C", local, "push", "-q", remote("carol", "carol/notes", "password2"), "HEAD:new");
}
