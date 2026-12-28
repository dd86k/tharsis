/// What the pages of a repository show.
module sections.pages;

import std.algorithm.searching : count;
import std.algorithm.sorting : sort;
import std.array : join, replace, replicate, split;
import std.format : format;
import harness;

/// Address of the repository.
private string site;

/// Commit that the submodule is at.
private enum SUBMODULE = "0123456789012345678901234567890123456789";

/// Content of data.bin after the second change.
private enum BINARY = "a\0c";

///
void testPages()
{
	string repository = work ~ "/projects/site";
	run(["git", "init", "-q", "--bare", repository]);
	run(["git", "-C", repository, "fast-import", "--quiet"], history());
	string first = git(repository, "rev-parse", "refs/tags/v1");
	string second = git(repository, "rev-parse", "v2^{commit}");
	string merge = git(repository, "rev-parse", "master");
	string big = git(repository, "rev-parse", "refs/heads/big");

	serve("--browse", work ~ "/projects");
	site = url ~ "/repos/site";
	checkChangesets(first, second, merge, big, git(repository, "rev-parse", "master^{tree}"));
	checkFiles(first);
	checkRaw();
	checkChangelog();
	checkCompare(first, second, big, git(repository, "rev-parse", "long~59"));
	checkRefs();
	checkHeads(first);
}

/// Input of git fast-import for the repository. No files are checked out, as not all
/// systems can have their names.
private string history()
{
	size_t commits;

	string text(string content)
	{
		return format("data %d\n%s\n", content.length, content);
	}

	string quote(string path)
	{
		return format(`"%s"`, path.replace(`\`, `\\`).replace(`"`, `\"`));
	}

	string file(string path, string content, string mode = "100644")
	{
		return format("M %s inline %s\n%s", mode, quote(path), text(content));
	}

	// Has mark :1 for the first one, and so on
	string commit(string branch, string message, string changes = null, string author = "Tester")
	{
		commits++;
		string person = format("<tester@localhost> %d +0000\n", 1_700_000_000 + commits);
		return format("commit refs/heads/%s\nmark :%d\nauthor %s %scommitter Tester %s%s%s",
			branch, commits, author, person, person, text(message), changes);
	}

	string script = "<script>alert(1)</script>";
	string stream = commit("master", "First change\n",
		file("src/deep/list.txt", "one\ntwo\nthree\n") ~
		file("data.bin", "a\0b") ~
		file("photo.PNG", "not really") ~
		file("logo.svg", format(`<svg xmlns="http://www.w3.org/2000/svg">%s</svg>`, script)) ~
		file("page.html", script ~ "\n") ~
		file("<b> & #1?.txt", "odd\n") ~
		file(`a"b\c.txt`, "quoted\n") ~
		file("README.md", format("# Site\n\n[List](src/deep/list.txt)\n\n![Photo](photo.PNG)\n\n%s\n", script)) ~
		file("link", "src/deep/list.txt", "120000") ~
		format("M 160000 %s module\n", SUBMODULE));
	stream ~= "reset refs/tags/v1\nfrom :1\n\n";
	// Named like a branch
	stream ~= "reset refs/tags/big\nfrom :1\n\n";
	stream ~= commit("master", "Second <b>change</b>\n\nIts <i>body</i>\n",
		file("src/deep/list.txt", "one\n2\nthree\n") ~
		file("data.bin", BINARY) ~
		"R page.html moved.html\n", "Eve i");
	stream ~= "tag v2\nfrom :2\ntagger Tester <tester@localhost> 1700000002 +0000\n" ~ text("Second release\n");
	stream ~= commit("topic/a&b", "Topic change\n", "from :1\n" ~ file("topic.txt", "topic\n"));
	stream ~= commit("master", "Merge topic\n", "merge :3\n" ~ file("topic.txt", "topic\n"));
	stream ~= commit("big", "Big change\n",
		"from :4\n" ~ file("big.txt", ("x".replicate(99) ~ "\n").replicate(11_000)));
	foreach (size_t i; 1 .. 61)
		stream ~= commit("long", format("Long %d.\n", i));
	return stream;
}

/// Options to request a page of the repository, with fields as NAME=VALUE.
private string[] optionsFor(string path, string[] fields)
{
	string[] options = ["-G"];
	foreach (string field; fields)
		options ~= ["--data-urlencode", field];
	return options ~ [site ~ path];
}

/// Content of a page of the repository.
private string show(string path, string[] fields...)
{
	return page(VISITOR, optionsFor(path, fields));
}

/// Status of a page of the repository.
private string statusFor(string path, string[] fields...)
{
	return status(VISITOR, optionsFor(path, fields));
}

///
private void checkChangesets(string first, string second, string merge, string big, string tree)
{
	string content = show("/changeset/" ~ second);
	has("message", content, "Second &lt;b&gt;change&lt;/b&gt;");
	has("message body", content, "Its &lt;i&gt;body&lt;/i&gt;");
	has("parent", content, "/repos/site/changeset/" ~ first);
	has("tag", content, `href="/repos/site/changelog?at=v2">v2</a>`);
	has("counts", content, "3 files changed, 1 added, 1 deleted");
	has("line before", content, `<td class="line">2</td><td class="line"></td><td>-two</td>`);
	has("line after", content, `<td class="line"></td><td class="line">2</td><td>+2</td>`);
	has("line around", content, `<td class="line">3</td><td class="line">3</td><td> three</td>`);
	has("renamed", content, `moved.html</a> <span class="muted">from page.html</span>`);
	has("binary", content, "Binary files a/data.bin and b/data.bin differ");
	lacks("unchanged", content, "README.md");
	content = show("/changeset/" ~ first);
	lacks("first", content, "Parent:");
	has("escaped content", content, "+&lt;script&gt;alert(1)&lt;/script&gt;");
	lacks("content", content, "<script>");
	has("submodule added", content, "+Subproject commit " ~ SUBMODULE);
	has("quoted name", content, `<summary class="panel-title">a&quot;b\c.txt</summary>`);
	same("links to files", content.between(`href="#file-`, `"`).sort.join(" "),
		content.between(`id="file-`, `"`).sort.join(" "));
	content = show("/changeset/" ~ merge);
	has("merge", content, "compared with its first parent");
	has("merge counts", content, "1 file changed, 1 added, 0 deleted");
	same("merge parents", format("%d", content.count("Parent:")), "2");
	has("big diff", show("/changeset/" ~ big), "too big to show entirely");
	has("short hash", show("/changeset/" ~ second[0 .. 12]), second);
	foreach (string name; ["missing", "HEAD~1", "--help", "0".replicate(40), tree])
		same(format("changeset '%s'", name), statusFor("/changeset/" ~ name), "404");
}

///
private void checkFiles(string first)
{
	string content = show("/files");
	foreach (string name; ["&lt;b&gt; &amp; #1?.txt", "README.md", "data.bin", "link", "logo.svg", "module",
		"moved.html", "photo.PNG", "src", "topic.txt"])
		has("files", content, format(">%s</a>", name));
	has("odd name", content, "path=%3Cb%3E%20%26%20%231%3F.txt");
	has("submodule", content, "@ " ~ SUBMODULE[0 .. 12]);
	content = show("/files", "path=src/deep");
	has("folder", content, "path=src/deep/list.txt");
	has("folder above", content, `path=src">..</a>`);
	has("file", show("/files", "path=src/deep/list.txt"),
		`<tr id="L2"><td class="line"><a href="#L2">2</a></td><td>2</td>`);
	has("file before", show("/files", "path=src/deep/list.txt", "at=v1"), "<td>two</td>");
	has("file at a hash", show("/files", "path=src/deep/list.txt", "at=" ~ first), "<td>two</td>");
	has("odd file", show("/files", "path=<b> & #1?.txt"), "<td>odd</td>");
	has("quoted file", show("/files", `path=a"b\c.txt`), "<td>quoted</td>");
	has("binary file", show("/files", "path=data.bin"), "This is a binary file");
	has("image", show("/files", "path=photo.PNG"), `<img src="/repos/site/raw?at=master&amp;path=photo.PNG"`);
	has("link", show("/files", "path=link"), "Symbolic link to <code>src/deep/list.txt</code>");
	has("submodule page", show("/files", "path=module"), "Submodule at");
	has("big file", show("/files", "path=big.txt", "at=heads/big"), "too big to show");
	content = show("/files", "path=moved.html");
	has("escaped file", content, "<td>&lt;script&gt;alert(1)&lt;/script&gt;</td>");
	lacks("file", content, "<script>");
	foreach (string path; ["missing", "src/missing", "README.md/x", "../site", "src/", "/src", "src//deep", ".git"])
	{
		same(format("files path '%s'", path), statusFor("/files", "path=" ~ path), "404");
		same(format("raw path '%s'", path), statusFor("/raw", "path=" ~ path), "404");
	}
	foreach (string at; ["missing", "HEAD~1", "--help", "v1..v2"])
	{
		foreach (string name; ["changelog", "files", "raw"])
			same(format("%s at '%s'", name, at), statusFor("/" ~ name, "path=README.md", "at=" ~ at), "404");
	}
}

///
private void checkRaw()
{
	foreach (string path; ["", "src", "module"])
		same(format("raw path '%s'", path), statusFor("/raw", "path=" ~ path), "404");
	same("raw content", show("/raw", "path=data.bin"), BINARY);
	string[string] types = [
		"moved.html": "text/plain; charset=utf-8",
		"data.bin":   "application/octet-stream",
		"photo.PNG":  "image/png",
		"logo.svg":   "image/svg+xml",
	];
	foreach (string path, string type; types)
	{
		string head = page(VISITOR, ["-D", "-", "-o", NULL_FILE] ~ optionsFor("/raw", ["path=" ~ path]));
		has("raw " ~ path, head, format("Content-Type: %s\r\n", type));
		has("raw " ~ path, head, "X-Content-Type-Options: nosniff");
		has("raw " ~ path, head, "sandbox");
	}
}

///
private void checkChangelog()
{
	string content = show("");
	has("summary branches", content, "<dt>Branches:</dt><dd>4</dd><dt>Tags:</dt><dd>3</dd>");
	has("clone URL", content, format(`<code class="copy">%s</code>`, site));
	has("readme link", content, `href="/repos/site/files?at=master&amp;path=src/deep/list.txt"`);
	has("readme image", content, `src="/repos/site/raw?at=master&amp;path=photo.PNG"`);
	lacks("readme script", content, "<script>");
	content = show("/changelog");
	has("changelog", content, "Merge topic");
	has("changelog", content, "First change");
	has("changelog", content, "Eve i");
	has("graph", content, "<svg");
	lacks("other branch", content, "Big change");
	content = show("/changelog", "at=topic/a&b");
	has("changelog of a branch", content, "Changelog of topic/a&amp;b");
	has("changelog of a branch", content, "<option selected>topic/a&amp;b</option>");
	lacks("changelog of a branch", content, "Second &lt;b&gt;");
	lacks("changelog of a tag", show("/changelog", "at=v1"), "Topic change");
	has("branch named like a tag", show("/changelog", "at=heads/big"), "Big change");
	lacks("tag named like a branch", show("/changelog", "at=tags/big"), "Big change");

	content = show("/changelog", "at=long");
	has("first page", content, "Long 60.");
	has("first page", content, "Long 11.");
	lacks("first page", content, "Long 10.");
	has("first page", content, `at=long&amp;page=2">Older`);
	lacks("first page", content, "Newer");
	content = show("/changelog", "at=long", "page=2");
	has("second page", content, "Long 10.");
	has("second page", content, "Long 1.");
	lacks("second page", content, "Long 11.");
	has("second page", content, `at=long&amp;page=1">`);
	lacks("second page", content, "Older");
	has("past the end", show("/changelog", "at=long", "page=3"), "No more changesets");
	foreach (string number; ["0", "-1", "x", "99999999999999999999"])
		same(format("page '%s'", number), statusFor("/changelog", "page=" ~ number), "400");
}

///
private void checkCompare(string first, string second, string big, string start)
{
	string content = show("/compare", "from=topic/a&b", "into=v2");
	has("diverged", content, "topic/a&amp;b is 1 changeset ahead of v2, and 1 behind.");
	has("compared changeset", content, "Topic change");
	lacks("changeset of the other", content, "Its <i>");
	lacks("changeset of the other", content, "/changeset/" ~ second);
	lacks("changeset in common", content, "/changeset/" ~ first);
	has("since the last in common", content, "Compared with " ~ first[0 .. 12]);
	has("compared files", content, "1 file changed, 1 added, 0 deleted");
	has("compared diff", content, "<td>+topic</td>");
	lacks("change of the other", content, "moved.html");
	has("chosen", content, "<option selected>topic/a&amp;b</option>");
	has("chosen", content, "<option selected>v2</option>");
	has("swap", content, "/repos/site/compare?from=v2&amp;into=topic/a%26b");
	content = show("/compare", "from=v2", "into=topic/a&b");
	has("swapped", content, "v2 is 1 changeset ahead of topic/a&amp;b, and 1 behind.");
	has("swapped files", content, "3 files changed, 1 added, 1 deleted");
	has("swapped rename", content, `moved.html</a> <span class="muted">from page.html</span>`);
	content = show("/compare", "from=" ~ big);
	has("into the current branch", content, big ~ " is 1 changeset ahead of master, and 0 behind.");
	lacks("nothing behind", content, "Compared with");
	has("big comparison", content, "too big to show entirely");
	content = show("/compare", "from=topic/a&b");
	has("merged", content, "Nothing to merge, master has all changesets of topic/a&amp;b.");
	lacks("merged", content, "changed,");
	has("unrelated", show("/compare", "from=long"), "no history in common");
	content = show("/compare", "from=long", "into=" ~ start);
	has("many changesets", content, "long is 59 changesets ahead");
	has("many changesets", content, "Long 11.");
	lacks("many changesets", content, "Long 10.");
	has("many changesets", content, "Only the newest 50 are listed.");
	foreach (string[] fields; [[], ["from="], ["from=", "into=v2"]])
	{
		content = show("/compare", fields);
		has("nothing chosen", content, `<option value="" selected>Choose one</option>`);
		lacks("nothing chosen", content, "Swap");
	}
	foreach (string name; ["missing", "HEAD~1", "--help", "v1..v2", "^v1"])
	{
		same(format("compare from '%s'", name), statusFor("/compare", "from=" ~ name), "404");
		same(format("compare into '%s'", name), statusFor("/compare", "from=v1", "into=" ~ name), "404");
	}

	enum LINK = "/repos/site/compare?from=%s&amp;into=master";
	has("link in the changelog", show("/changelog", "at=v1"), format(LINK, "v1"));
	lacks("link in the changelog", show("/changelog"), "/compare");
	has("link in the refs", show("/refs"), format(LINK, "topic/a%26b"));
	lacks("link in the refs", show("/refs"), format(LINK, "master"));
}

///
private void checkRefs()
{
	string content = show("/refs");
	foreach (string name; ["master", "long", "topic/a&amp;b", "heads/big", "tags/big", "v1", "v2"])
		has("refs", content, format(">%s</a>", name));
	has("tag message", content, "Second release");
}

/// Check that HEAD answers like GET, only without a body.
private void checkHeads(string first)
{
	has("robots", page(VISITOR, url ~ "/robots.txt"), "User-agent: *\nDisallow: /*?\n");
	foreach (string path; ["/", "/about", "/robots.txt", "/style.css", "/repos", "/repos/site", "/repos/site/changelog",
		"/repos/site/changeset/" ~ first, "/repos/site/compare?from=v2&into=v1", "/repos/site/files",
		"/repos/site/raw?path=README.md", "/repos/site/refs", "/repos/missing"])
	{
		// Over one connection, which a body after the first would break
		string[] answers = page(VISITOR,
			"-I", "-o", NULL_FILE, "-w", "%{http_code} %header{content-length} %{size_download} 0\n", url ~ path,
			"--next", "-s", "-A", "tharsis-tests",
			"-o", NULL_FILE, "-w", "%{http_code} %{size_download} 0 %{num_connects}\n", url ~ path).split("\n");
		same("HEAD " ~ path, answers[0], answers[1]);
	}
}
