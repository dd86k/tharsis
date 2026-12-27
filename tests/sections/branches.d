/// Managing branches in the settings.
module sections.branches;

import std.format : format;
import harness;

///
void testBranches()
{
	serveForge();
	string local = makeLocal();
	string repos = url ~ "/repos";
	string tools = repos ~ "/alice/tools";
	string settings = tools ~ "/settings";
	string branches = settings ~ "/branches";
	string disk = data ~ "/repos/alice/tools";
	string saved = format("303 %s?saved=1", settings);
	string origin = remote("alice", "alice/tools");
	void push(string[] refs...)
	{
		run(["git", "-C", local, "push", "-q", origin] ~ refs);
	}
	/// Status of a form sent as alice.
	string send(string action, string fields)
	{
		return status("alice", "-d", fields, branches ~ "/" ~ action);
	}

	// Without its default branch, like after git changed it
	create("alice", "tools", "public=on");
	has("while empty", page("alice", settings), "The default is going to be main.");
	has("first push while empty", page("alice", tools), "First push");
	same("default while empty", send("default", "branch=main"), "400");
	push("HEAD:refs/heads/trunk");
	git(disk, "symbolic-ref", "HEAD", "refs/heads/main");
	string content = page("alice", tools);
	has("hint", content, "The default branch, main, does not exist");
	has("hint for the owner", content, `href="/repos/alice/tools/settings#branches"`);
	lacks("no first push", content, "First push");
	lacks("hint as visitor", page(VISITOR, tools), "/settings");
	has("missing default", page("alice", settings), "main (does not exist)");

	// Default
	foreach (string action; ["default", "protect", "unprotect", "rename", "delete"])
	{
		string form = "branch=trunk&name=x&confirm=on";
		same(action ~ " as visitor", status(VISITOR, "-d", form, branches ~ "/" ~ action),
			format("303 %s/login?next=/repos", url));
		same(action ~ " as user", status("Bob", "-d", form, branches ~ "/" ~ action), "403");
		same(action ~ " from elsewhere",
			status("alice", "-H", "Origin: http://evil", "-d", form, branches ~ "/" ~ action), "403");
	}
	foreach (string branch; ["", "main", "HEAD", "-x", "refs/heads/trunk"])
		same(format("default '%s'", branch), send("default", "branch=" ~ branch), "400");
	same("default", send("default", "branch=trunk"), saved);
	same("default on disk", git(disk, "symbolic-ref", "HEAD"), "refs/heads/trunk");
	content = page(VISITOR, tools);
	has("shows its changes", content, "Local change");
	has("shows its name", content, "<dt>Default branch:</dt><dd>trunk</dd>");
	has("chosen", page("alice", settings), `<option value="trunk" selected>`);
	lacks("nothing to delete", page("alice", settings), "/branches/delete");
	run(["git", "clone", "-q", origin, work ~ "/clone"]);
	same("clones start with it", git(work ~ "/clone", "symbolic-ref", "HEAD"), "refs/heads/trunk");

	// Renaming, with a pull request into and from the branches
	string first = git(local, "rev-parse", "HEAD");
	commit(local, "Topic change");
	push("HEAD:refs/heads/topic", first ~ ":refs/heads/old/one");
	string pull = tools ~ "/pulls/1";
	same("pull request", status("alice", "-d", "from=topic&into=alice/tools:trunk&title=x", tools ~ "/pulls/new"),
		"303 " ~ pull);
	foreach (string name; ["", "HEAD", "a..b", "$(id)", "topic", "topic/x", "old"])
		same(format("rename to '%s'", name),
			status("alice", "--data-urlencode", "name=" ~ name, "-d", "branch=trunk", branches ~ "/rename"), "400");
	content = page("alice", "-d", "branch=topic&name=%3Cb%3E", branches ~ "/rename");
	has("refill name", content, `value="&lt;b&gt;"`);
	has("refill branch", content, `<option value="topic" selected>`);
	same("rename missing", send("rename", "branch=gone&name=x"), "400");
	same("rename default", send("rename", "branch=trunk&name=main"), saved);
	same("stays the default", git(disk, "symbolic-ref", "HEAD"), "refs/heads/main");
	same("rename below itself", send("rename", "branch=topic&name=topic/new"), saved);
	same("refs", git(disk, "for-each-ref", "--format=%(refname)", "refs/heads"),
		"refs/heads/main\nrefs/heads/old/one\nrefs/heads/topic/new");
	content = page("alice", pull);
	has("pull request into", content, "into <b>main</b>");
	has("pull request from", content, "<b>topic/new</b>");
	commit(local, "Later change");
	push("HEAD:refs/heads/topic/new");
	string head = git(local, "rev-parse", "HEAD");
	check("pull request follows", eventually(() => git(disk, "rev-parse", "refs/pull/1/head") == head), "it does not");

	// Deleting
	same("delete default", send("delete", "branch=main&confirm=on"), "400");
	same("delete missing", send("delete", "branch=gone&confirm=on"), "400");
	same("delete without confirming", send("delete", "branch=topic/new"), "400");
	same("delete", send("delete", "branch=topic/new&confirm=on"), saved);
	same("delete as admin", status("root", "-d", "branch=old/one&confirm=on", branches ~ "/delete"), saved);
	same("only the default remains", git(disk, "for-each-ref", "--format=%(refname)", "refs/heads"), "refs/heads/main");
	has("pull request keeps its changes", page("alice", pull), "Later change");

	// Named like a tag, or like nothing the forms would create
	push("HEAD:refs/tags/main", "HEAD:refs/heads/-x", "HEAD:refs/heads/HEAD");
	same("delete default having a tag", send("delete", "branch=main&confirm=on"), "400");
	same("rename odd one", send("rename", "branch=-x&name=x"), saved);
	same("delete odd one", send("delete", "branch=HEAD&confirm=on"), saved);
	same("default next to a tag", send("default", "branch=x"), saved);
	same("back to the one having a tag", send("default", "branch=main"), saved);
	same("not the tag", git(disk, "symbolic-ref", "HEAD"), "refs/heads/main");
	has("chosen next to a tag", page("alice", settings), `<option value="main" selected>`);

	// The files of a work tree would not follow
	git(disk, "worktree", "add", "-q", work ~ "/tree", "x");
	same("delete checked out", send("delete", "branch=x&confirm=on"), "400");
}
