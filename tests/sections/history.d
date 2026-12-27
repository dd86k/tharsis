/// Changes to a single file or directory.
module sections.history;

import std.algorithm.searching : count;
import std.file : mkdir, write;
import std.format : format;
import harness;

///
void testHistory()
{
	serveForge();
	string local = makeLocal();
	string tools = url ~ "/repos/alice/tools";
	string log = tools ~ "/changelog";
	void save(string file, string content, string message)
	{
		write(local ~ "/" ~ file, content);
		git(local, "add", ".");
		commit(local, message);
	}
	mkdir(local ~ "/src");
	string content = "one\ntwo\nthree\nfour\n";
	save("src/old.d", content, "Add the file");
	string before = git(local, "rev-parse", "HEAD");
	git(local, "mv", "src/old.d", "src/new.d");
	commit(local, "Move the file");
	save("src/other.d", "x", "Add another");
	save("src/new.d", content ~ "five\n", "Change the file");
	save("src/*.d", "x", "Add an odd name");
	git(local, "rm", "-q", "src/other.d");
	commit(local, "Remove another");
	create("alice", "tools", "public=on");
	run(["git", "-C", local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main"]);

	string file = "?at=main&amp;path=src/new.d";
	has("button of a file", page(VISITOR, tools ~ "/files?at=main&path=src/new.d"), "/changelog" ~ file);
	has("button of a directory", page(VISITOR, tools ~ "/files?at=main&path=src"), "/changelog?at=main&amp;path=src\"");
	lacks("button of the root", page(VISITOR, tools ~ "/files"), ">History</a>");

	content = page(VISITOR, log ~ "?at=main&path=src/new.d");
	has("title", content, "History of ");
	has("change", content, "Change the file");
	has("move", content, "Move the file");
	foreach (string other; ["Add the file", "Add another", "Remove another", "Local change", `class="graph"`])
		lacks("history of a file", content, other);
	has("links to the changes of the file", content, "#file-");
	has("earlier name", content, format(`/changelog?at=%s&amp;path=src/old.d">src/old.d</a>`, before));
	content = page(VISITOR, log ~ "?at=" ~ before ~ "&path=src/old.d");
	has("history of the earlier name", content, "Add the file");
	lacks("nothing before that", content, "before that");
	content = page(VISITOR, log ~ "?path=src");
	has("history of a directory", content, "Remove another");
	has("all of it", content, "Add the file");
	lacks("not the rest", content, "Local change");
	has("deleted file", page(VISITOR, log ~ "?path=src/other.d"), "Remove another");
	content = page(VISITOR, log ~ "?path=src/*.d");
	has("name like a pattern", content, "Add an odd name");
	lacks("is not one", content, "Change the file");
	has("missing file", page(VISITOR, log ~ "?path=nope"), "No changesets have this path.");
	same("malformed path", status(VISITOR, log ~ "?path=../x"), "404");
	has("whole changelog", page(VISITOR, log), `class="graph"`);

	// Pages
	foreach (size_t i; 0 .. 51)
		save("many", format("%d", i), format("Many %d.", i));
	run(["git", "-C", local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main"]);
	content = page(VISITOR, log ~ "?path=many");
	same("full page", format("%d", content.count("class=\"subject\"")), "50");
	has("next page", content, "path=many&amp;page=2");
	content = page(VISITOR, log ~ "?path=many&page=2");
	has("last page", content, "Many 0.");
	lacks("last page has the rest", content, "Many 1.");
}
