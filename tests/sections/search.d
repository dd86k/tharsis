/// Searching through the files of a repository.
module sections.search;

import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm.searching : any, canFind, count;
import std.array : replicate;
import std.file : exists, mkdir, write;
import std.format : format;
import std.process : tryWait;
import harness;

/// Address of the search page.
private string search;

///
void testSearch()
{
	serveForge("--visitor-header", "X-Real-IP", "--visitor-rate", "1000");
	string local = makeLocal();
	mkdir(local ~ "/src");
	mkdir(local ~ "/src/sub");
	write(local ~ "/src/a.d", "int Needle;\r\n\n\tneedle(\"<b>\"); // NEEDLE\n");
	write(local ~ "/src/sub/b.d", "needle in b\n-e needle.*\n");
	write(local ~ "/src/*.d", "star needle\n");
	write(local ~ "/top:1.txt", "caf\xc3\xa9 needle\n");
	write(local ~ "/data.bin", "needle in binary\0\n");
	write(local ~ "/many.txt", "again and again\n".replicate(600));
	write(local ~ "/wide.txt", "x".replicate(5000) ~ "wide" ~ "y".replicate(5000));
	git(local, "add", ".");
	commit(local, "Add files");
	string first = git(local, "rev-parse", "HEAD");
	create("alice", "tools", "public=on");
	git(local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main");
	write(local ~ "/later.txt", "needle later\n");
	git(local, "add", ".");
	commit(local, "Add another");
	git(local, "push", "-q", remote("alice", "alice/tools"), "HEAD:refs/heads/side");
	search = url ~ "/repos/alice/tools/search";
	checkFound(first);
	checkPlaces();
	checkRefused();
	checkConfiguration();
	version (Posix)
		checkSlow();
}

/// Page for something to find, with more arguments.
private string find(string text, string more = null)
{
	return page(VISITOR, "-G", "--data-urlencode", "q=" ~ text, search ~ "?" ~ more);
}

/// Check what is found and how it shows.
private void checkFound(string first)
{
	string content = find("needle");
	has("menu", page(VISITOR, url ~ "/repos/alice/tools"), `<a href="/repos/alice/tools/search?at=main">Search</a>`);
	has("ended page", content, "</html>");
	has("total", content, "Showing 6 lines in 4 files.");
	has("file", content, `<a href="/repos/alice/tools/files?at=main&amp;path=src/a.d">src/a.d</a>`);
	has("line number", content, `path=src/a.d#L3">3</a>`);
	has("other case", content, "int <mark>Needle</mark>;</td>");
	has("each one", content, "\t<mark>needle</mark>(&quot;&lt;b&gt;&quot;); // <mark>NEEDLE</mark></td>");
	has("odd name", content, `path=top%3A1.txt#L1">1</a>`);
	has("UTF-8", content, "café <mark>needle</mark>");
	has("text kept", content, `value="needle"`);
	foreach (string other; ["data.bin", "later", "class=\"notice", "autofocus"])
		lacks("other", content, other);

	content = find("needle", "case=on");
	has("match case", content, "Showing 5 lines in 4 files.");
	lacks("not another case", content, "<mark>Needle</mark>");
	has("still ticked", content, `name="case" checked>`);
	has("not a pattern", find("needle.*"), "Showing 1 line in 1 file.");
	has("not an option", find("-e needle"), "<mark>-e needle</mark>.*");
	has("spaces kept", find("e i"), "needl<mark>e i</mark>n b");
	has("quote", find(`("<`), `value="(&quot;&lt;"`);
	content = find("nowhere");
	has("nothing", content, "Nothing found.");
	lacks("nothing", content, "Showing");
	content = find("wide");
	has("long line", content, "&hellip;</span>" ~ "x".replicate(100) ~ "<mark>wide</mark>" ~
		"y".replicate(300) ~ "<span");

	has("another branch", find("needle later", "at=side"), "path=later.txt#L1");
	has("commit", find("needle", "at=" ~ first), "files?at=" ~ first);
	same("only the start", page(VISITOR, "-I", "-o", NULL_FILE, "-w", "%{http_code}", search ~ "?q=needle"), "200");
}

/// Check searching in a folder or a file.
private void checkPlaces()
{
	string tools = url ~ "/repos/alice/tools";
	has("button of a folder", page(VISITOR, tools ~ "/files?path=src"), "/search?at=main&amp;path=src\">Search</a>");
	foreach (string path; ["", "?path=src/a.d"])
		lacks("no button", page(VISITOR, tools ~ "/files" ~ path), "path=src\">Search</a>");
	string content = find("needle", "path=src/sub");
	has("folder", content, "Showing 2 lines in 1 file.");
	has("only there", content, "Only in ");
	has("way back", content, `search?at=main&amp;q=needle">Search everywhere</a>`);
	has("stays there", content, `name="path" value="src/sub"`);
	has("not a pattern", find("needle", "path=src/*.d"), "Showing 1 line in 1 file.");

	content = find("again");
	has("first of a file", content, "Showing 10 lines in 1 file.");
	has("others", content, `search?at=main&amp;path=many.txt&amp;q=again">More in this file`);
	content = find("again", "path=many.txt");
	has("only a file", content, "Showing 500 lines in 1 file.");
	has("too many", content, "There is more than fits here.");
	same("all shown", format("%d", content.count("class=\"line\"")), "500");
	lacks("no link to itself", content, "More in this file");
	same("missing folder", status(VISITOR, search ~ "?q=a&path=nope"), "404");
	same("climbing", status(VISITOR, search ~ "?q=a&path=../x"), "404");
	same("missing branch", status(VISITOR, search ~ "?q=a&at=nope"), "404");
}

/// Check what cannot be searched for, and where.
private void checkRefused()
{
	string content = page(VISITOR, search);
	has("form", content, " autofocus>");
	lacks("nothing asked", content, "Nothing found");
	foreach (string bad; ["%20", "a%0Ab", "a%00", "a".replicate(201)])
	{
		same("bad text", status(VISITOR, search ~ "?q=" ~ bad), "400");
		has("why", page(VISITOR, search ~ "?q=" ~ bad), "Search for a single line, with up to 200 characters.");
	}
	create("alice", "secret");
	string secret = url ~ "/repos/alice/secret/search";
	has("empty repository", page("alice", secret ~ "?q=a"), "There are no changesets on main yet.");
	string missing = status(VISITOR, url ~ "/repos/alice/nope/search?q=a%20b&case=on");
	same("private like missing", status(VISITOR, secret ~ "?q=a%20b&case=on"),
		format("303 %s/login?next=/repos/alice/secret/search%%3Fq%%3Da%%2520b%%26case%%3Don", url));
	check("same for missing", missing.canFind("/login?next="), missing);
	same("private for others", status("Bob", secret ~ "?q=a"), "404");
}

/// Check that the configuration of the repository changes nothing.
private void checkConfiguration()
{
	string repository = data ~ "/repos/alice/tools";
	string expected = find("needle");
	string proof = work ~ "/converted";
	foreach (string[2] setting; [["grep.patternType", "perl"], ["grep.column", "true"], ["color.ui", "always"],
		["color.grep", "always"], ["submodule.recurse", "true"], ["diff.evil.textconv", "touch " ~ proof ~ "; cat"]])
		git(repository, "config", setting[0], setting[1]);
	mkdir(repository ~ "/info");
	write(repository ~ "/info/attributes", "*.d diff=evil\n");
	same("same page", find("needle"), expected);
	check("nothing ran", exists(proof) == false, "a program did");
}

/// Check searches that take too long.
version (Posix) private void checkSlow()
{
	import std.file : remove;

	// Git waits for someone to write to it. NOTE: That can hold up any other file too
	string repository = data ~ "/repos/alice/tools";
	string blob = git(repository, "rev-parse", "main:wide.txt");
	string file = format("%s/objects/%s/%s", repository, blob[0 .. 2], blob[2 .. $]);
	remove(file);
	run(["mkfifo", file]);
	create("alice", "fast", "public=on");
	git(work ~ "/local", "push", "-q", remote("alice", "alice/fast"), "HEAD:main");
	string slow = search ~ "?q=needle";
	string fast = url ~ "/repos/alice/fast/search?q=needle";

	string[] visitor = ["-H", "X-Real-IP: 192.0.2.1"];
	Program[] running;
	foreach (size_t i; 0 .. 3)
		running ~= start(curl(VISITOR) ~ visitor ~ ["-o", NULL_FILE, slow]);
	// Asking for another before could take the place of one
	check("one is refused", eventually(() => running.any!(program => tryWait(program.pid).terminated)), "all run");
	same("another of a visitor", status(VISITOR, visitor ~ fast), "429");
	has("why", page(VISITOR, visitor ~ fast), "Visitors can run 2 searches at once, and this address already does.");
	same("form", status(VISITOR, visitor ~ search), "200");
	has("someone else", page(VISITOR, "-H", "X-Real-IP: 192.0.2.2", fast), "Showing ");
	foreach (Program program; running)
		stop(program);
	check("after they left", eventually(() => status(VISITOR, visitor ~ fast) == "200"), "still refused");

	// As many as run at once
	MonoTime begin = MonoTime.currTime;
	running = null;
	foreach (size_t i; 0 .. 4)
		running ~= start(curl("alice") ~ [slow]);
	foreach (size_t i; 0 .. 20)
		same("pages meanwhile", status("alice", url ~ "/repos/alice/fast"), "200");
	Thread.sleep(2.seconds);
	Program waiting = start(curl("alice") ~ [fast]);
	Thread.sleep(500.msecs);
	check("pages do not wait", MonoTime.currTime - begin < 8.seconds, "they do");
	check("another has to wait", tryWait(waiting.pid).terminated == false, "it did not");
	foreach (Program program; running)
	{
		string content = finish(program).output;
		has("took too long", content, "Stopped after 10 seconds, so not all files were searched.");
		has("ended page", content, "</html>");
	}
	has("its turn", finish(waiting).output, "Showing ");
}
