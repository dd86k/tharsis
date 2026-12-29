/// Only browsing a folder.
module sections.browse;

import std.file : mkdirRecurse, write;
import harness;

///
void testBrowse()
{
	string projects = work ~ "/projects";
	mkdirRecurse(projects ~ "/plain");
	run(["git", "init", "-q", projects ~ "/work"]);
	write(projects ~ "/work/README.md", "# Hello\n");
	git(projects ~ "/work", "add", ".");
	commit(projects ~ "/work", "First change");
	run(["git", "clone", "-q", "--bare", projects ~ "/work", projects ~ "/new"]);
	// Its configuration must not run anything
	run(["git", "init", "-q", "--bare", projects ~ "/evil"]);
	write(projects ~ "/evil/HEAD", "ref: refs/heads/$(id)\n");

	serve("--browse", projects);
	string content = page(VISITOR, url ~ "/repos");
	has("list", content, `href="/repos/work"`);
	lacks("list", content, "plain");
	lacks("list", content, `href="/new"`);
	content = page(VISITOR, url ~ "/repos/work");
	has("summary", content, "First change");
	has("readme", content, "Hello</h1>");
	foreach (string path; ["/repos/work/archive?format=zip", "/repos/work/blame?path=README.md", "/repos/work/changelog",
		"/repos/work/changelog.atom", "/repos/work/tags.atom",
		"/repos/work/files", "/repos/work/refs", "/repos/work/search", "/repos/work/raw?path=README.md", "/repos/new"])
		same(path, status(VISITOR, url ~ path), "200");
	foreach (string path; ["/repos/plain", "/repos/work%2f.git", "/repos/work/settings", "/new", "/login", "/users",
		"/repos/work/fork", "/repos/work/forks", "/repos/work/pulls", "/repos/work/x"])
		same(path, status(VISITOR, "--path-as-is", url ~ path), "404");
	same("climbing", status(VISITOR, "--path-as-is", url ~ "/repos/.."), "400");
	ok("clone", "git", "clone", "-q", url ~ "/repos/work", work ~ "/browsed");
	refused("push", "only for browsing", "git", "-C", work ~ "/browsed", "push", "origin", "HEAD:other");
}
