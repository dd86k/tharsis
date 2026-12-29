/// Renaming and deleting repositories.
module sections.manage;

import std.algorithm.searching : count, startsWith;
import std.array : split;
import std.file : dirEntries, DirEntry, exists, rename, SpanMode;
import std.format : format;
import harness;

///
void testManage()
{
	serveForge();
	string local = makeLocal();
	string repos = url ~ "/repos";
	string bobs = data ~ "/repos/Bob";
	string old = repos ~ "/Bob/old/settings";
	string renamed = repos ~ "/Bob/new/settings";
	create("Bob", "tools");
	create("Bob", "old");
	create("alice", "private");
	status("Bob", "-d", "public=on&name=carol&access=write", old);
	ok("push before renaming", "git", "-C", local, "push", "-q", remote("Bob", "Bob/old"), "HEAD:main");
	string form = "name=x&confirm=on";
	foreach (string action; ["description", "issues", "rename", "delete"])
	{
		same(action ~ " as visitor", status(VISITOR, "-d", form, old ~ "/" ~ action),
			format("303 %s/login?next=/repos", url));
		same(action ~ " as user", status("alice", "-d", form, old ~ "/" ~ action), "403");
		same(action ~ " as writer", status("carol", "-d", form, old ~ "/" ~ action), "403");
		same(action ~ " unreadable",
			status("Bob", "-d", form, format("%s/alice/private/settings/%s", repos, action)), "404");
		same(action ~ " from elsewhere",
			status("Bob", "-H", "Origin: http://evil", "-d", form, old ~ "/" ~ action), "403");
		same(action ~ " using a link", status("Bob", format("%s/%s?%s", old, action, form)), "404");
	}
	foreach (string name; ["", ".git", "../x", "../alice/x", "a/b", "a b", "a.", "tools", "old"])
		same(format("rename to '%s'", name),
			status("Bob", "--data-urlencode", "name=" ~ name, old ~ "/rename"), "400");
	has("refill name", page("Bob", "-d", "name=%3Cb%3E", old ~ "/rename"), `value="&lt;b&gt;"`);
	same("delete without confirming", status("Bob", "-d", "x=y", old ~ "/delete"), "400");
	same("still there", list(bobs), "old tools");

	same("rename", status("Bob", "-d", "name=new", old ~ "/rename"), format("303 %s?saved=1", renamed));
	same("old name", status("Bob", repos ~ "/Bob/old"), "404");
	same("stays public", status(VISITOR, repos ~ "/Bob/new"), "200");
	has("keeps changes", page(VISITOR, repos ~ "/Bob/new"), "Local change");
	ok("keeps members", "git", "-C", local, "push", "-q", remote("carol", "Bob/new"), "HEAD:carol");
	create("Bob", "old");
	same("old name used again", status("carol", repos ~ "/Bob/old"), "404");
	same("rename as admin", status("root", "-d", "name=admins", old ~ "/rename"),
		format("303 %s/Bob/admins/settings?saved=1", repos));

	// One curl for all, separate ones start too far apart
	string[] renames = ["curl", "-q", "--parallel", "--parallel-immediate", "--parallel-max", "16"];
	foreach (size_t i; 0 .. 16)
	{
		if (i)
			renames ~= "--next";
		renames ~= curl("Bob")[2 .. $] ~ ["-o", NULL_FILE, "-w", "%{http_code}\n", "-d", format("name=one%d", i),
			renamed ~ "/rename"];
	}
	string[] answers = run(renames).split;
	same("rename at once", format("%d renamed, %d not found", answers.count("303"), answers.count("404")),
		"1 renamed, 15 not found");
	foreach (string name; list(bobs).split)
	{
		if (name.startsWith("one"))
			status("Bob", "-d", "name=new", format("%s/Bob/%s/settings/rename", repos, name));
	}
	same("still public", status(VISITOR, repos ~ "/Bob/new"), "200");

	same("delete", status("Bob", "-d", "confirm=on", renamed ~ "/delete"), format("303 %s/Bob", repos));
	same("deleted", status("Bob", repos ~ "/Bob/new"), "404");
	refused("push to deleted", "not found", "git", "-C", local, "push", remote("Bob", "Bob/new"), "HEAD:main");
	same("delete as admin", status("root", "-d", "confirm=on", repos ~ "/Bob/admins/settings/delete"),
		format("303 %s/Bob", repos));
	same("only others remain", list(bobs), "tools");
	foreach (string name; ["admins", "new"])
		check("in the trash", findTrashed(name).length > 0, "no " ~ name);
	string trashed = findTrashed("new");
	has("trash is whole", git(trashed, "log", "--format=%s", "main"), "Local change");
	foreach (string path; [".trash", ".trash/Bob"])
		same(path ~ " is no page", status("root", repos ~ "/" ~ path), "404");
	rename(trashed, bobs ~ "/new");
	same("restored is private", status("carol", repos ~ "/Bob/new"), "404");
	same("restored", status("Bob", repos ~ "/Bob/new"), "200");

	// Access must not outlive the repository
	string tools = repos ~ "/Bob/tools";
	status("Bob", "-d", "public=on&name=carol&access=write", tools ~ "/settings");
	same("shared", status("carol", tools), "200");
	removeFolder(bobs ~ "/tools");
	create("Bob", "tools");
	same("recreated as visitor", status(VISITOR, tools), format("303 %s/login?next=/repos/Bob/tools", url));
	same("recreated as former member", status("carol", tools), "404");
}

/// Path of a deleted repository of Bob, or empty.
private string findTrashed(string name)
{
	foreach (DirEntry entry; dirEntries(data ~ "/repos/.trash", SpanMode.shallow))
	{
		string path = format("%s/Bob/%s", entry.name, name);
		if (exists(path))
			return path;
	}
	return "";
}
