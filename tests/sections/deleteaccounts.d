/// Deleting accounts.
module sections.deleteaccounts;

import std.format : format;
import harness;

///
void testDeleteAccounts()
{
	serveForge();
	string users = url ~ "/users";
	string repository = url ~ "/repos/Bob/shared";
	create("alice", "tools");
	create("Bob", "shared");
	status("Bob", "-d", "name=alice&access=read", repository ~ "/settings");
	same("shared", status("alice", repository), "200");
	same("delete without confirming", status("root", "-d", "x=y", users ~ "/alice/delete"), "400");
	same("delete owner", status("root", "-d", "confirm=on", users ~ "/alice/delete"), "400");
	same("owner stays", status("alice", url ~ "/repos/alice/tools"), "200");
	status("alice", "-d", "confirm=on", url ~ "/repos/alice/tools/settings/delete");
	same("delete former owner", status("root", "-d", "confirm=on", users ~ "/alice/delete"), "303 " ~ users);
	same("session of deleted", status("alice", url ~ "/account"), format("303 %s/login?next=/account", url));
	same("log in as deleted", login("alice", "password1", "second"), "403");
	status("root", "-d", "name=alice&password=password1", users);
	same("name used again", login("alice"), "303");
	same("gets no access", status("alice", repository), "404");
}
