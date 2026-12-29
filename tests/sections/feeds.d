/// Atom feeds of commits and tags.
module sections.feeds;

import std.algorithm.searching : count;
import std.array : replace;
import std.file : mkdir, write;
import std.format : format;
import harness;

/// Address of the public repository.
private string tools;

///
void testFeeds()
{
	serveForge();
	tools = url ~ "/repos/alice/tools";
	create("alice", "tools", "public=on");
	create("alice", "secret");
	checkEmpty();
	string local = makeLocal();
	string first = git(local, "rev-parse", "HEAD");
	mkdir(local ~ "/src");
	write(local ~ "/src/a&b.d", "x");
	git(local, "add", ".");
	// Rebased long after it was written
	run(["git", "-C", local, "-c", "user.name=Eve <i>", "commit", "-q", "--date=2001-02-03T04:05:06Z",
		"-m", "Add <b>\x1b[1m\n\nIts & body"]);
	string second = git(local, "rev-parse", "HEAD");
	git(local, "tag", "v1", first);
	git(local, "tag", "-a", "-m", "Second <release>", "v2");
	git(local, "branch", "old", first);
	foreach (string name; ["tools", "secret"])
		git(local, "push", "-q", "--tags", remote("alice", "alice/" ~ name), "HEAD:main", "old");
	checkCommits(first, second);
	checkTags(local);
	checkLinks();
	checkAccess();
	checkMany(local);
	checkLimits();
}

/// Check that feeds can be followed before there is anything in them.
private void checkEmpty()
{
	foreach (string name; ["changelog", "tags"])
	{
		string content = page(VISITOR, format("%s/%s.atom", tools, name));
		has("empty " ~ name, content, format("<id>%s/%s.atom</id>", tools, name));
		has("empty " ~ name, content, "<updated>1970-01-01T00:00:00Z</updated>");
		lacks("empty " ~ name, content, "<entry>");
	}
}

/// Check the feed of commits.
private void checkCommits(string first, string second)
{
	string headers = page(VISITOR, "-I", tools ~ "/changelog.atom");
	has("type", headers, "Content-Type: application/atom+xml; charset=utf-8\r\n");
	string content = page(VISITOR, tools ~ "/changelog.atom");
	same("commits", format("%d", content.count("<entry>")), "2");
	has("title", content, "<title>alice/tools changelog of main</title>");
	has("page", content, format(`<link rel="alternate" type="text/html" href="%s/changelog?at=main"/>`, tools));
	string newest = between(content, "<entry>", "</entry>")[0];
	has("newest first", newest, format("<id>%s/changeset/%s</id>", tools, second));
	has("link", newest, format(`href="%s/changeset/%s"/>`, tools, second));
	has("subject", newest, "<title>Add &lt;b&gt;\uFFFD[1m</title>");
	has("author", newest, "<author><name>Eve i</name></author>");
	has("body", newest, "\n\nIts &amp;amp; body&lt;/pre&gt;</content>");
	lacks("address of the author", content, "tester@localhost");
	has("author date", newest, "<published>2001-02-03T04:05:06Z</published>");
	lacks("commit date", newest, "<updated>2001");
	has("date of the feed", content.replace(newest, ""), "<updated>" ~ between(newest, "<updated>", "<")[0]);

	content = page(VISITOR, tools ~ "/changelog.atom?at=old");
	has("branch", content, first);
	lacks("other branch", content, second);
	content = page(VISITOR, tools ~ "/changelog.atom?at=main&path=src/a%26b.d");
	has("path", content, second);
	has("changes of the file", content, second ~ "#file-");
	has("own address", content, format(`<link rel="self" type="application/atom+xml" href="%s/%s"/>`, tools,
		"changelog.atom?at=main&amp;path=src/a%26b.d"));
	lacks("others", content, first);
	same("missing branch", status(VISITOR, tools ~ "/changelog.atom?at=nope"), "404");
	same("malformed path", status(VISITOR, tools ~ "/changelog.atom?path=../x"), "404");
	has("behind a proxy", page(VISITOR, "-H", "X-Forwarded-Proto: https", "-H", "Host: git.example.org",
		tools ~ "/changelog.atom"), "<id>https://git.example.org/repos/alice/tools/changelog.atom");
	same("bad host", status(VISITOR, "-H", "Host: a/b", tools ~ "/changelog.atom"), "400");
}

/// Check the feed of tags.
private void checkTags(string local)
{
	string content = page(VISITOR, tools ~ "/tags.atom");
	same("tags", format("%d", content.count("<entry>")), "2");
	has("tag", content, "<title>v2</title>");
	has("message", content, "Second &amp;lt;release&amp;gt;");
	has("lightweight tag", content, "<title>v1</title>");
	string id = "<id>" ~ tools ~ "/changelog?at=refs/tags/v1</id>";
	has("ID", content, id);
	has("link", content, format(`href="%s/changelog?at=v1"/>`, tools));
	same("ID leads there", status(VISITOR, tools ~ "/changelog?at=refs/tags/v1"), "200");

	git(local, "push", "-q", remote("alice", "alice/tools"), "HEAD:refs/heads/v1");
	content = page(VISITOR, tools ~ "/tags.atom");
	has("ID next to a branch of that name", content, id);
	has("link next to a branch of that name", content, format(`href="%s/changelog?at=tags/v1"/>`, tools));
	lacks("branch", content, "main");
}

/// Check where feeds are linked.
private void checkLinks()
{
	enum LINK = `<link rel="alternate" type="application/atom+xml" title="%s" href="/repos/alice/tools/%s">`;
	string content = page(VISITOR, tools);
	has("summary", content, format(LINK, "Changelog", "changelog.atom"));
	has("summary", content, format(LINK, "Tags", "tags.atom"));
	has("shown in the summary", content, `<a href="/repos/alice/tools/tags.atom">Tags</a>`);
	has("refs", page(VISITOR, tools ~ "/refs"), format(LINK, "Tags", "tags.atom"));
	content = page(VISITOR, tools ~ "/changelog?at=old&path=file");
	has("history", content, format(LINK, "alice/tools/file history", "changelog.atom?at=old&amp;path=file"));
	has("shown in the history", content, `href="/repos/alice/tools/changelog.atom?at=old&amp;path=file">Feed</a>`);
	lacks("files", page(VISITOR, tools ~ "/files"), "application/atom+xml");
}

/// Check who can read the feeds of a private repository.
private void checkAccess()
{
	foreach (string name; ["changelog", "tags"])
	{
		string feed = format("%s/repos/alice/secret/%s.atom", url, name);
		same(name ~ " as visitor", status(VISITOR, feed), "401");
		has(name ~ " as visitor", page(VISITOR, "-i", feed), "WWW-Authenticate: Basic ");
		same(name ~ " of a session", status("alice", feed), "200");
		same(name ~ " of the session of another", status("Bob", feed), "404");
		same(name ~ " of a login", status(VISITOR, "-u", "alice:password1", feed), "200");
		same(name ~ " of the login of another", status(VISITOR, "-u", "Bob:password1", feed), "404");
		same(name ~ " of a wrong login", status(VISITOR, "-u", "alice:password2", feed), "401");
		same(name ~ " of a missing repository", status(VISITOR, feed.replace("secret", "nope")), "401");
	}
	same("login on other pages", status(VISITOR, "-u", "alice:password1", url ~ "/repos/alice/secret")[0 .. 3], "303");
}

/// Check that visitors are limited, but not readers sending a login.
private void checkLimits()
{
	stopAll();
	serve("--data", data, "--visitor-header", "X-Real-IP", "--visitor-rate", "3");
	tools = url ~ "/repos/alice/tools";
	string[] from = ["-H", "X-Real-IP: 192.0.2.1"];
	foreach (string expected; ["200", "200", "200", "429"])
		same("visitor", status(VISITOR, from ~ [tools ~ "/tags.atom"]), expected);
	same("login", status(VISITOR, from ~ ["-u", "Bob:password1", tools ~ "/tags.atom"]), "200");
}

/// Check that a feed ends somewhere, and that merges do not hide newer commits.
private void checkMany(string local)
{
	string stream;
	void commits(string branch, size_t number, long time, string from)
	{
		foreach (size_t i; 0 .. number)
			stream ~= format("commit refs/heads/%s\ncommitter T <t@localhost> %d +0000\ndata <<E\n%s %d.\nE\n%s",
				branch, time + i, branch, i, i == 0 ? from : "");
	}
	commits("line", 1, 1_000, "");
	commits("side", 60, 2_000, "from refs/heads/line\n");
	commits("line", 40, 3_000, "");
	stream ~= "commit refs/heads/line\ncommitter T <t@localhost> 4000 +0000\ndata <<E\nMerged.\nE\n"~
		"merge refs/heads/side\n";
	run(["git", "-C", local, "fast-import", "--quiet"], stream);
	git(local, "push", "-q", remote("alice", "alice/tools"), "line");
	string content = page(VISITOR, tools ~ "/changelog.atom?at=line");
	same("entries", format("%d", content.count("<entry>")), "50");
	has("merge", content, "<title>Merged.</title>");
	has("first after the side", content, "<title>line 0.</title>");
	has("last of the side", content, "<title>side 59.</title>");
	lacks("past the end", content, "<title>side 50.</title>");
}
