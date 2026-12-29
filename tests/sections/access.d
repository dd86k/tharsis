/// Who can see, clone, and push to what.
module sections.access;

import std.file : exists, mkdirRecurse, readText, write;
import std.format : format;
import harness;

///
void testAccess()
{
	serveForge();
	create("alice", "tools");
	create("Bob", "tools", "public=on");
	string repos = url ~ "/repos";
	same("private as owner", status("alice", repos ~ "/alice/tools"), "200");
	same("private in other case", status("alice", repos ~ "/ALICE/tools"), "200");
	same("private as admin", status("root", repos ~ "/alice/tools"), "200");
	same("public as visitor", status(VISITOR, repos ~ "/Bob/tools"), "200");
	// Whatever cannot be read looks like it does not exist
	foreach (string path; ["alice/tools", "alice/missing", "nobody/tools", "alice", "nobody"])
	{
		same(path ~ " as visitor", status(VISITOR, repos ~ "/" ~ path),
			format("303 %s/login?next=/repos/%s", url, path));
		same(path ~ " as user", status("Bob", repos ~ "/" ~ path), "404");
	}
	foreach (string path; ["archive?format=zip", "blame?path=file", "changelog", "changeset/main", "compare?from=main",
		"files", "fork", "forks", "issues", "issues/1", "issues/new", "pulls", "pulls/1", "pulls/new", "raw?path=file",
		"refs", "releases", "releases/1", "releases/1/file", "releases/new", "settings"])
	{
		same(format("private %s as visitor", path), status(VISITOR, repos ~ "/alice/tools/" ~ path)[0 .. 3], "303");
		same(format("private %s as user", path), status("Bob", repos ~ "/alice/tools/" ~ path), "404");
	}
	same("fork unreadable", status("Bob", "-d", "name=x", repos ~ "/alice/tools/fork"), "404");
	same("comparison after login", status(VISITOR, repos ~ "/alice/tools/compare?from=a%26b&into=main"),
		format("303 %s/login?next=/repos/alice/tools/compare%%3Ffrom%%3Da%%2526b%%26into%%3Dmain", url));
	same("encoded slash", status("Bob", repos ~ "/alice%2ftools"), "404");
	same("climbing", status("root", "--path-as-is", repos ~ "/alice/.."), "400");
	string content = page(VISITOR, repos);
	has("list as visitor", content, "Bob/tools");
	lacks("list as visitor", content, "alice");
	content = page("alice", repos);
	has("list as owner", content, "alice/tools");
	has("list as owner", content, "Bob/tools");
	content = page("alice", repos ~ "/alice");
	has("own list", content, "alice/tools");
	lacks("own list", content, "Bob/tools");
	same("own empty list", status("carol", repos ~ "/carol"), "200");
	content = page("root", repos ~ "?q=BOB");
	has("search", content, "Bob/tools");
	lacks("search", content, "alice/tools");

	string local = makeLocal();
	string no = work ~ "/no";
	ok("push as owner", "git", "-C", local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main");
	has("pushed", page("alice", repos ~ "/alice/tools"), "Local change");
	ok("clone as owner", "git", "clone", "-q", remote("alice", "alice/tools"), work ~ "/clone");
	same("cloned", readText(work ~ "/clone/file"), "hello\n");
	ok("push as admin", "git", "-C", local, "push", "-q", remote("root", "alice/tools"), "HEAD:admin");
	refused("clone as visitor", "could not read Username", "git", "clone", repos ~ "/alice/tools", no);
	refused("clone as user", "not found", "git", "clone", remote("Bob", "alice/tools"), no);
	refused("clone using a wrong password", "Authentication failed",
		"git", "clone", remote("alice", "alice/tools", "password2"), no);
	refused("push as user", "not found", "git", "-C", local, "push", remote("Bob", "alice/tools"), "HEAD:bob");
	refused("push to public", "not push", "git", "-C", local, "push", remote("alice", "Bob/tools"), "HEAD:main");
	refused("push to public as visitor", "could not read Username",
		"git", "-C", local, "push", repos ~ "/Bob/tools", "HEAD:main");
	refused("push hidden ref", "hidden ref",
		"git", "-C", local, "push", remote("alice", "alice/tools"), "HEAD:refs/notes/x");

	string repository = data ~ "/repos/alice/tools";
	string hooked = work ~ "/hooked";
	mkdirRecurse(repository ~ "/hooks");
	foreach (string kind; ["pre-receive", "update", "post-receive", "post-update", "reference-transaction"])
	{
		string hook = repository ~ "/hooks/" ~ kind;
		write(hook, format("#!/bin/sh\ntouch \"%s\"\n", hooked));
		version (Posix)
		{
			import std.conv : octal;
			import std.file : setAttributes;
			setAttributes(hook, octal!755);
		}
		git(repository, "config", format("hook.x-%s.command", kind), format("touch '%s'", hooked));
		git(repository, "config", format("hook.x-%s.event", kind), kind);
	}
	commit(local, "Second change");
	ok("push with hooks", "git", "-C", local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main");
	check("hooks stay off", exists(hooked) == false, "a hook ran");
}
