/// Which changeset each line of a file comes from.
module sections.blame;

import std.algorithm.searching : any, canFind, count;
import std.array : replicate;
import std.file : exists, mkdir, write;
import std.format : format;
import std.process : tryWait;
import harness;

/// Address of the repository.
private string tools;

///
void testBlame()
{
	serveForge("--visitor-header", "X-Real-IP", "--visitor-rate", "1000");
	string local = makeLocal();
	string save(string file, string content, string message)
	{
		write(local ~ "/" ~ file, content);
		git(local, "add", ".");
		commit(local, message);
		return git(local, "rev-parse", "HEAD");
	}
	mkdir(local ~ "/src");
	write(local ~ "/data.bin", "a\0b");
	write(local ~ "/empty", "");
	string first = save("src/old.d", "one\ntwo\nthree\nfour\nfive\n", "Add <the> file");
	git(local, "mv", "src/old.d", "src/caf\xc3\xa9 & co.d");
	commit(local, "Move the file");
	string moved = git(local, "rev-parse", "HEAD");
	string second = save("src/caf\xc3\xa9 & co.d", "one\n<2>\nthree\nfour\nfive\n", "Change a line");
	// Not with the others, as it would crowd them out of the page of their changeset
	save("big", ("x".replicate(99) ~ "\n").replicate(11_000), "Add a big file");
	create("alice", "tools", "public=on");
	git(local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main");
	tools = url ~ "/repos/alice/tools";
	checkLines(first, moved, second);
	checkPlaces(first);
	checkConfiguration();
	version (Posix)
		checkSlow(local);
}

/// Page for a file, with more arguments.
private string show(string path, string more = null)
{
	return page(VISITOR, "-G", "--data-urlencode", "path=" ~ path, tools ~ "/blame?" ~ more);
}

/// Path of the file after it moved.
private enum FILE = "src/caf\xc3\xa9 & co.d";

/// Check where lines come from, and the links to there.
private void checkLines(string first, string moved, string second)
{
	string content = show(FILE);
	has("ended page", content, "</html>");
	has("title", content, "Blame of ");
	same("groups", format("%d", content.count("class=\"origin\"")), "3");
	has("first line", content, `<tr id="L1"><td class="origin" rowspan="1"><div><a class="hash" href="` ~
		"/repos/alice/tools/changeset/" ~ first ~ "#file-");
	has("changed line", content, `<tr id="L2"><td class="origin" rowspan="1"><div><a class="hash" href="` ~
		"/repos/alice/tools/changeset/" ~ second ~ "#file-");
	has("lines in a row", content, `<tr id="L3"><td class="origin" rowspan="3">`);
	has("code", content, `<td class="line"><a href="#L2">2</a></td><td>&lt;2&gt;</td>`);
	has("message", content, "Add &lt;the&gt; file</div>");
	has("author", content, `<span class="author">Tester</span>`);
	same("only changes have a before", format("%d", content.count("Blame before this changeset\" aria")), "1");
	has("before", content, format(`/blame?at=%s&amp;path=src/caf%%C3%%A9%%20%%26%%20co.d"`, moved));
	lacks("complete", content, `class="notice`);

	// The anchor has to exist there, also for the name before the move
	foreach (string hash; [first, second])
	{
		string[] places = content.between("/changeset/" ~ hash ~ "#", `"`);
		check("has a place", places.length != 0, "none");
		foreach (string place; places)
			has("changes of the file", page(VISITOR, tools ~ "/changeset/" ~ hash), format(`id="%s"`, place));
	}
	content = show(FILE, "at=" ~ moved);
	same("all from the first", format("%d", content.count("class=\"origin\"")), "1");
	has("all from the first", content, `rowspan="5"`);
	has("by the earlier name", show("src/old.d", "at=" ~ first), `rowspan="5"`);
}

/// Check links to blames, and what has none.
private void checkPlaces(string first)
{
	string link = `/repos/alice/tools/blame?at=main&amp;path=src/caf%C3%A9%20%26%20co.d">Blame</a>`;
	has("button", page(VISITOR, "-G", "--data-urlencode", "path=" ~ FILE, tools ~ "/files"), link);
	foreach (string path; ["", "?path=src"])
		lacks("no button", page(VISITOR, tools ~ "/files" ~ path), ">Blame</a>");
	string content = show(FILE);
	has("way back", content, `/files?at=main&amp;path=src/caf%C3%A9%20%26%20co.d">File</a>`);
	has("history", content, `/changelog?at=main&amp;path=src/caf%C3%A9%20%26%20co.d">History</a>`);
	has("binary", show("data.bin"), "This is a binary file.");
	has("too big", show("big"), "This file is too big to show.");
	lacks("empty", show("empty"), "notice");
	foreach (string path; ["", "src", "nope", "../x", "src/old.d"])
		same(format("path '%s'", path), status(VISITOR, tools ~ "/blame?path=" ~ path), "404");
	same("missing branch", status(VISITOR, tools ~ "/blame?path=file&at=nope"), "404");
	same("only the start", page(VISITOR, "-I", "-o", NULL_FILE, "-w", "%{http_code}", tools ~ "/blame?path=file"),
		"200");
	create("alice", "secret");
	same("empty repository", status("alice", url ~ "/repos/alice/secret/blame?path=file"), "404");
	same("private", status(VISITOR, url ~ "/repos/alice/secret/blame?path=file"),
		format("303 %s/login?next=/repos/alice/secret/blame%%3Fpath%%3Dfile", url));
}

/// Check that the configuration of the repository changes nothing.
private void checkConfiguration()
{
	string repository = data ~ "/repos/alice/tools";
	string expected = show(FILE);
	string proof = work ~ "/converted";
	foreach (string[2] setting; [["blame.ignoreRevsFile", work ~ "/missing"], ["blame.showEmail", "true"],
		["blame.blankBoundary", "true"], ["color.ui", "always"], ["i18n.logOutputEncoding", "UTF-16"],
		["diff.evil.textconv", "touch " ~ proof ~ "; cat"]])
		git(repository, "config", setting[0], setting[1]);
	if (exists(repository ~ "/info") == false)
		mkdir(repository ~ "/info");
	write(repository ~ "/info/attributes", "*.d diff=evil\n");
	same("same page", show(FILE), expected);
	check("nothing ran", exists(proof) == false, "a program did");
}

/// Check blames that take too long.
version (Posix) private void checkSlow(string local)
{
	import std.file : remove;

	create("alice", "fast", "public=on");
	git(local, "push", "-q", remote("alice", "alice/fast"), "HEAD:main");
	// Git waits for someone to write to it. Only an earlier version, as the page needs the last
	string repository = data ~ "/repos/alice/tools";
	string blob = git(repository, "rev-parse", "main~2:" ~ FILE);
	string file = format("%s/objects/%s/%s", repository, blob[0 .. 2], blob[2 .. $]);
	remove(file);
	run(["mkfifo", file]);
	string slow = tools ~ "/blame?path=src/caf%C3%A9%20%26%20co.d";
	string fast = url ~ "/repos/alice/fast/blame?path=file";

	string[] visitor = ["-H", "X-Real-IP: 192.0.2.1"];
	Program[] running;
	foreach (size_t i; 0 .. 3)
		running ~= start(curl(VISITOR) ~ visitor ~ [slow]);
	// Asking for another before could take the place of one
	check("one is refused", eventually(() => running.any!(program => tryWait(program.pid).terminated)), "all run");
	same("another of a visitor", status(VISITOR, visitor ~ fast), "429");
	has("why", page(VISITOR, visitor ~ fast), "Visitors can run 2 blames at once, and this address already does.");
	has("someone else", page(VISITOR, "-H", "X-Real-IP: 192.0.2.2", fast), "</html>");
	same("searches", status(VISITOR, visitor ~ (url ~ "/repos/alice/fast/search?q=hello")), "200");
	size_t late;
	foreach (Program program; running)
	{
		string content = finish(program).output;
		if (content.canFind("Visitors can run 2 blames at once"))
			continue;
		late++;
		has("took too long", content, "Stopped after 10 seconds, so the oldest changes are missing.");
		has("still has the lines", content, "<td>five</td>");
		has("ended page", content, "</html>");
	}
	same("others run", format("%d", late), "2");
	same("after they ended", status(VISITOR, visitor ~ fast), "200");
}
