/// Who can search code.
module sections.searchaccess;

import std.file : mkdir, rename, write;
import std.format : format;
import harness;

/// Address of the repository.
private string tools;

///
void testSearchAccess()
{
	string local = makeLocal();
	mkdir(local ~ "/src");
	write(local ~ "/src/a.d", "needle\n");
	git(local, "add", ".");
	commit(local, "Add a file");

	serveTools(local, "accounts");
	checkShown("visitor", VISITOR, false);
	checkShown("account", "alice", true);
	checkShown("other account", "Bob", true);
	same("search as visitor", status(VISITOR, tools ~ "/search?q=needle"),
		format("303 %s/login?next=/repos/alice/tools/search%%3Fq%%3Dneedle", url));
	has("search as account", page("Bob", tools ~ "/search?q=needle"), "Showing 1 line in 1 file.");

	rename(data, work ~ "/data.before");
	serveTools(local, "none");
	foreach (string user; [VISITOR, "alice", "root"])
	{
		checkShown("turned off", user, false);
		same("search turned off", status(user, tools ~ "/search?q=needle"), "404");
	}

	serve("--browse", work, "--search", "none");
	tools = url ~ "/repos/local";
	string content = page(VISITOR, tools);
	has("browsing", content, "Changelog</a>");
	lacks("browsing", content, "/repos/local/search");
	same("search when browsing", status(VISITOR, tools ~ "/search?q=needle"), "404");
}

/// Serve a repository having what is in local, with --search set to who.
private void serveTools(string local, string who)
{
	serveForge("--search", who);
	create("alice", "tools", "public=on");
	git(local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main");
	tools = url ~ "/repos/alice/tools";
}

/// Check if user gets links to the search, on pages of each kind.
private void checkShown(string what, string user, bool shown)
{
	foreach (string path; ["", "/files?path=src", "/releases", "/pulls"])
	{
		string content = page(user, tools ~ path);
		has(what, content, "Changelog</a>");
		if (shown)
			has(what ~ path, content, "/repos/alice/tools/search");
		else
			lacks(what ~ path, content, "/repos/alice/tools/search");
	}
	if (shown)
		has(what, page(user, tools ~ "/files?path=src"), `path=src">Search</a>`);
}
