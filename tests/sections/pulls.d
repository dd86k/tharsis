/// Pull requests.
module sections.pulls;

import std.array : replicate;
import std.file : append, exists, mkdirRecurse, readText, write;
import std.format : format;
import harness;

/// Address of the repositories.
string repos;
/// Address of the pull requests of alice/tools.
string pulls;
/// Folder to push from.
string local;

///
void testPulls()
{
	prepare();
	checkForm();
	checkCreated();
	checkComments();
	checkStates();
	checkMerged();
	checkSources();
	checkWithin();
	checkConfiguration();
	checkGone();
}

/// Host alice/tools and its fork Bob/tools, both public with what is in local.
void prepare()
{
	serveForge();
	repos = url ~ "/repos";
	pulls = repos ~ "/alice/tools/pulls";
	local = makeLocal();
	create("alice", "tools", "public=on");
	push("alice", "alice/tools", "HEAD:refs/heads/main");
	status("Bob", "-d", "name=tools&public=on", repos ~ "/alice/tools/fork");
}

/// Commit a file called name holding text, on top of what is there.
void change(string name, string text)
{
	write(local ~ "/" ~ name, text ~ "\n");
	git(local, "add", ".");
	commit(local, "Change <" ~ name ~ ">");
}

/// Push refs as user.
void push(string user, string repository, string[] refs...)
{
	run(["git", "-C", local, "push", "-qf", remote(user, repository)] ~ refs);
}

/// Create a pull request from a branch into another as user. Its status.
string propose(string user, string source, string from, string into, string title = "A title")
{
	return status(user, "-d", "from=" ~ from, "-d", "into=" ~ into, "--data-urlencode", "title=" ~ title,
		"--data-urlencode", "description=Some *text* <b>", format("%s/%s/pulls/new", repos, source));
}

/// Wait until a page has text.
void waitFor(string name, string address, string text)
{
	import std.algorithm.searching : canFind;
	check(name, eventually(() => page("alice", address).canFind(text)), "never got '" ~ text ~ "'");
}

/// Check who gets the form, and what it accepts.
private void checkForm()
{
	git(local, "checkout", "-q", "-b", "topic");
	change("one", "first");
	push("Bob", "Bob/tools", "topic");
	string form = repos ~ "/Bob/tools/pulls/new";

	has("no pull requests", page(VISITOR, pulls), "None here");
	lacks("button as visitor", page(VISITOR, pulls), "pulls/new");
	has("hint to fork", page("Bob", pulls), `<a href="/repos/alice/tools/fork">`);
	has("button", page("Bob", repos ~ "/Bob/tools/pulls"), `href="/repos/Bob/tools/pulls/new"`);
	has("button when comparing", page("Bob", repos ~ "/Bob/tools/compare?from=topic"),
		`href="/repos/Bob/tools/pulls/new?from=topic"`);
	lacks("button for others", page("carol", repos ~ "/Bob/tools/compare?from=topic"), "pulls/new");

	same("form as visitor", status(VISITOR, form ~ "?from=topic"),
		format("303 %s/login?next=/repos/Bob/tools/pulls/new%%3Ffrom%%3Dtopic", url));
	same("form of others", status("carol", form), "403");
	same("as visitor", propose(VISITOR, "Bob/tools", "topic", "alice/tools:main")[0 .. 3], "303");
	same("as another user", propose("carol", "Bob/tools", "topic", "alice/tools:main"), "403");
	same("from elsewhere", status("Bob", "-H", "Origin: http://evil", "-d", "from=topic&into=alice/tools:main&title=x",
		form), "403");

	string content = page("Bob", form);
	has("nothing chosen", content, `<option value="" selected>Choose one</option>`);
	has("into the original", content, `<option value="alice/tools:main" selected>alice/tools:main</option>`);
	has("into itself", content, `<option value="Bob/tools:main">main</option>`);
	lacks("nothing chosen", content, "Create pull request");
	content = page("Bob", form ~ "?from=topic&into=alice/tools:main");
	has("title from the commit", content, `name="title" value="Change &lt;one&gt;"`);
	has("commit", content, "topic is 1 changeset ahead of alice/tools:main, and 0 behind");
	has("changes", content, "<td>+first</td>");
	has("up to date", page("Bob", form ~ "?from=main"), "Nothing to merge");

	create("carol", "other", "public=on");
	foreach (string into; ["carol/other:main", "alice/missing:main", "alice/tools:missing", "alice/tools", "x"])
		same("into " ~ into, propose("Bob", "Bob/tools", "topic", into), "404");
	foreach (string from; ["missing", "--help", "main..topic"])
		same("from " ~ from, propose("Bob", "Bob/tools", from, "alice/tools:main"), "404");
	same("from nothing", propose("Bob", "Bob/tools", "", "alice/tools:main"), "400");
	same("nothing to merge", propose("Bob", "Bob/tools", "main", "alice/tools:main"), "400");
	foreach (string title; ["", " ", "a\nb", "x".replicate(201)])
		same(format("title '%.5s'", title), propose("Bob", "Bob/tools", "topic", "alice/tools:main", title), "400");
	content = page("Bob", "-d", "from=topic&into=alice/tools:main&title=&description=%3Ci%3E", form);
	has("filled again", content, "&lt;i&gt;</textarea>");
	has("nothing created", page(VISITOR, pulls), "None here");
}

/// Check a new pull request, for people and for git.
private void checkCreated()
{
	same("create", propose("Bob", "Bob/tools", "topic", "alice/tools:main", "My <title>"), "303 " ~ pulls ~ "/1");
	same("create again", propose("Bob", "Bob/tools", "topic", "alice/tools:main"), "400");
	string content = page(VISITOR, pulls ~ "/1");
	has("title", content, "#1 My &lt;title&gt;</h1>");
	has("state", content, `<span class="label open">open</span>`);
	has("author", content, "Bob wants to merge 1 changeset from");
	has("source", content, `<a href="/repos/Bob/tools">Bob/tools</a>:<b>topic</b>`);
	has("description", content, "Some <em>text</em>");
	lacks("description", content, "text</em> <b>\n");
	has("commit", content, "Change &lt;one&gt;");
	has("changes", content, "<td>+first</td>");
	has("comment as visitor", content, "Log in</a> to comment");
	foreach (string part; ["/edit", "/close", "/comment"])
		lacks("form as visitor", content, "/pulls/1" ~ part);
	content = page(VISITOR, pulls);
	has("list", content, `href="/repos/alice/tools/pulls/1">My &lt;title&gt;</a>`);
	has("list", content, "<b>1 open</b>");
	foreach (string number; ["0", "2", "-1", "x", "99999999999999999999"])
		same("number " ~ number, status(VISITOR, pulls ~ "/" ~ number), "404");
	has("not in the source", page("Bob", repos ~ "/Bob/tools/pulls"), "None here");

	string clone = work ~ "/clone";
	run(["git", "clone", "-q", repos ~ "/alice/tools", clone]);
	same("not cloned", git(clone, "for-each-ref", "--format=%(refname)", "refs/remotes"),
		"refs/remotes/origin/HEAD\nrefs/remotes/origin/main");
	ok("fetch", "git", "-C", clone, "fetch", "-q", "origin", "pull/1/head");
	same("fetched", git(clone, "rev-parse", "FETCH_HEAD"), git(local, "rev-parse", "topic"));
	foreach (string name; ["refs/pull/1/head", "refs/pull/9/head"])
		refused("push to " ~ name, "hidden ref",
			"git", "-C", local, "push", "-f", remote("alice", "alice/tools"), "HEAD:" ~ name);
	status("carol", "-d", "name=tools", repos ~ "/alice/tools/fork");
	same("not forked", git(data ~ "/repos/carol/tools", "for-each-ref", "--format=%(refname)"), "refs/heads/main");

	change("two", "second");
	push("Bob", "Bob/tools", "topic");
	waitFor("pushed to", pulls ~ "/1", "<td>+second</td>");
	content = page(VISITOR, pulls ~ "/1");
	has("told about the push", content, "The branch moved to");
	has("counted again", content, "wants to merge 2 changesets");
}

///
private void checkComments()
{
	string comment = pulls ~ "/1/comment";
	same("comment as visitor", status(VISITOR, "-d", "body=x", comment)[0 .. 3], "303");
	same("comment from elsewhere", status("carol", "-H", "Origin: http://evil", "-d", "body=x", comment), "403");
	foreach (string text; ["", "%20%0D%0A"])
		same("comment nothing", status("carol", "-d", "body=" ~ text, comment), "400");
	string big = work ~ "/big";
	write(big, "body=" ~ "x".replicate(64 * 1024 + 1));
	same("comment too much", status("carol", "-d", "@" ~ big, comment), "400");
	string answer = status("carol", "--data-urlencode", "body=I **like** it <script>x</script> [see](one)", comment);
	has("comment", answer, format("303 %s/1#event-", pulls));
	string content = page(VISITOR, pulls ~ "/1");
	has("comment", content, "carol commented");
	has("comment", content, "I <strong>like</strong> it");
	has("link in a comment", content, `href="/repos/alice/tools/files?at=main&amp;path=one"`);
	lacks("comment", content, "<script>");
}

///
private void checkStates()
{
	string pull = pulls ~ "/1";
	foreach (string action; ["close", "reopen", "edit"])
	{
		same(action ~ " as visitor", status(VISITOR, "-d", "title=x", pull ~ "/" ~ action)[0 .. 3], "303");
		same(action ~ " as another user", status("carol", "-d", "title=x", pull ~ "/" ~ action), "403");
	}
	lacks("buttons for others", page("carol", pull), "/pulls/1/close");
	same("reopen while open", status("Bob", "-d", "", pull ~ "/reopen"), "400");
	same("close as author", status("Bob", "-d", "body=Not+now", pull ~ "/close"), "303 " ~ pull);
	string content = page(VISITOR, pull);
	has("closed", content, `<span class="label closed">closed</span>`);
	has("closed", content, "Bob closed this");
	has("closed with a comment", content, "Not now");
	has("keeps its changes", content, "<td>+second</td>");
	same("close again", status("Bob", "-d", "", pull ~ "/close"), "400");
	has("none open", page(VISITOR, pulls), "None here");
	has("list of closed", page(VISITOR, pulls ~ "?state=closed"), "/pulls/1");

	change("three", "third");
	push("Bob", "Bob/tools", "topic");
	same("same branches again", propose("Bob", "Bob/tools", "topic", "alice/tools:main"), "303 " ~ pulls ~ "/2");
	same("reopen next to it", status("alice", "-d", "", pull ~ "/reopen"), "400");
	status("alice", "-d", "", pulls ~ "/2/close");
	lacks("closed ones stay", page(VISITOR, pull), "<td>+third</td>");
	same("reopen as owner", status("alice", "-d", "", pull ~ "/reopen"), "303 " ~ pull);
	waitFor("catches up", pull, "<td>+third</td>");

	foreach (string title; ["", "a%0Ab"])
		same("edit badly", status("Bob", "-d", "title=" ~ title, pull ~ "/edit"), "400");
	same("edit", status("Bob", "-d", "title=New+title&description=New+text", pull ~ "/edit"), "303 " ~ pull);
	content = page(VISITOR, pull);
	has("edited", content, "#1 New title</h1>");
	has("edited", content, "New text");
}

/// Check that merging by hand is noticed.
private void checkMerged()
{
	string pull = pulls ~ "/1";
	string clone = work ~ "/clone";
	git(clone, "commit", "-q", "--allow-empty", "-m", "Meanwhile");
	run(["git", "-C", clone, "push", "-q", remote("alice", "alice/tools"), "HEAD:refs/heads/main"]);
	waitFor("behind", pull, "It is 1 behind");
	has("still open", page(VISITOR, pull), "label open");
	git(clone, "fetch", "-q", "origin", "pull/1/head");
	git(clone, "merge", "-q", "--no-edit", "FETCH_HEAD");
	run(["git", "-C", clone, "push", "-q", remote("alice", "alice/tools"), "HEAD:refs/heads/main"]);
	waitFor("merged", pull, `<span class="label merged">merged</span>`);
	string content = page(VISITOR, pull);
	has("merged", content, "This was merged");
	has("keeps its changes", content, "<td>+third</td>");
	has("keeps its count", content, "wants to merge 3 changesets");
	lacks("nothing to try", content, "FETCH_HEAD");
	foreach (string action; ["close", "reopen"])
		same(action ~ " merged", status("alice", "-d", "", pull ~ "/" ~ action), "400");
	has("list of closed", page(VISITOR, pulls ~ "?state=closed"), "label merged");
	git(local, "fetch", "-q", repos ~ "/alice/tools", "main");
	git(local, "checkout", "-q", "-B", "main", "FETCH_HEAD");
}

/// Check what is told about private and deleted sources.
private void checkSources()
{
	change("four", "fourth");
	push("carol", "carol/tools", "HEAD:refs/heads/secret");
	status("carol", "-d", "x=y", repos ~ "/carol/tools/settings");
	has("warning", page("carol", repos ~ "/carol/tools/pulls/new?from=secret"),
		"Everyone who can read alice/tools will see these changes");
	same("from a private one", propose("carol", "carol/tools", "secret", "alice/tools:main"), "303 " ~ pulls ~ "/3");
	string content = page("alice", pulls ~ "/3");
	has("private source", content, "<b>secret</b> of a repository that is private");
	lacks("private source", content, "carol/tools");
	has("changes", content, "<td>+fourth</td>");
	has("source for its owner", page("carol", pulls ~ "/3"), "carol/tools</a>:<b>secret</b>");

	status("carol", "-d", "confirm=on", repos ~ "/carol/tools/settings/delete");
	content = page(VISITOR, pulls ~ "/3");
	has("deleted source", content, "<b>secret</b> of a repository that is gone");
	has("keeps its changes", content, "<td>+fourth</td>");
	ok("still fetched", "git", "-C", local, "fetch", "-q", repos ~ "/alice/tools", "pull/3/head");

	// Private ones have private pull requests
	create("alice", "hidden");
	push("alice", "alice/hidden", "HEAD~1:refs/heads/main", "HEAD:refs/heads/topic");
	string hidden = repos ~ "/alice/hidden/pulls";
	same("in a private one", propose("alice", "alice/hidden", "topic", "alice/hidden:main"),
		"303 " ~ hidden ~ "/1");
	foreach (string path; ["", "/1", "/new"])
	{
		same("private pulls" ~ path ~ " as visitor", status(VISITOR, hidden ~ path)[0 .. 3], "303");
		same("private pulls" ~ path ~ " as user", status("Bob", hidden ~ path), "404");
	}
	foreach (string action; ["comment", "close", "reopen", "edit"])
		same("private " ~ action, status("Bob", "-d", "body=x&title=x", hidden ~ "/1/" ~ action), "404");
}

/// Check pull requests inside of one repository.
private void checkWithin()
{
	string old = git(local, "rev-parse", "HEAD~1");
	push("alice", "alice/tools", "HEAD:refs/heads/feature");
	same("within", propose("alice", "alice/tools", "feature", "alice/tools:main"), "303 " ~ pulls ~ "/4");
	has("within", page(VISITOR, pulls ~ "/4"), "from <b>feature</b> into <b>main</b>");
	same("into itself", propose("alice", "alice/tools", "feature", "alice/tools:feature"), "400");

	// Taken back, which merges nothing
	push("alice", "alice/tools", old ~ ":refs/heads/feature");
	waitFor("taken back", pulls ~ "/4", "wants to merge 0 changesets");
	push("alice", "alice/tools", "HEAD:refs/heads/feature");
	waitFor("back again", pulls ~ "/4", "wants to merge 1 changeset ");
	has("still open", page(VISITOR, pulls ~ "/4"), "label open");

	push("alice", "alice/tools", ":feature");
	push("alice", "alice/tools", "HEAD:refs/heads/main");
	waitFor("merged after deleting the branch", pulls ~ "/4", "label merged");
	waitFor("merged after deleting the source", pulls ~ "/3", "label merged");
}

/// Check that nothing in a repository makes git run programs for a pull request.
private void checkConfiguration()
{
	string repository = data ~ "/repos/alice/tools";
	string config = readText(repository ~ "/config");
	string ran = work ~ "/ran";
	git(local, "checkout", "-q", "-b", "evil");
	change("five", "fifth");
	push("alice", "alice/tools", "evil");

	string hook = repository ~ "/hooks/reference-transaction";
	mkdirRecurse(repository ~ "/hooks");
	write(hook, format("#!/bin/sh\ntouch \"%s\"\n", ran));
	version (Posix)
	{
		import std.conv : octal;
		import std.file : setAttributes;
		setAttributes(hook, octal!755);
	}
	append(repository ~ "/config",
		format("[hook \"x\"]\n\tevent = reference-transaction\n\tcommand = touch %s\n", ran));
	same("with hooks", propose("alice", "alice/tools", "evil", "alice/tools:main"), "303 " ~ pulls ~ "/5");
	check("no hook ran", exists(ran) == false, "one did");

	// Turns the path to fetch from into a command
	append(repository ~ "/config", format("[protocol \"ext\"]\n\tallow = always\n"~
		"[url \"ext::touch %s \"]\n\tinsteadOf = %s\n", ran, data));
	change("six", "sixth");
	push("alice", "alice/tools", "evil");
	status("alice", "-d", "", pulls ~ "/5/close");
	write(repository ~ "/config", config);
	status("alice", "-d", "", pulls ~ "/5/reopen");
	waitFor("fetched after all", pulls ~ "/5", "<td>+sixth</td>");
	check("no command ran", exists(ran) == false, "one did");
}

/// Check what is left of people and repositories.
private void checkGone()
{
	status("root", "-d", "confirm=on", url ~ "/users/carol/delete");
	has("carol has repositories", page("root", url ~ "/users"), ">carol</a>");
	status("carol", "-d", "confirm=on", repos ~ "/carol/other/settings/delete");
	status("root", "-d", "confirm=on", url ~ "/users/carol/delete");
	lacks("carol is gone", page("root", url ~ "/users"), ">carol</a>");
	has("comment of nobody", page(VISITOR, pulls ~ "/1"), "Someone who left commented");
	has("pull request of nobody", page(VISITOR, pulls ~ "/3"), "Someone who left wants to merge");

	status("alice", "-d", "name=renamed", repos ~ "/alice/tools/settings/rename");
	pulls = repos ~ "/alice/renamed/pulls";
	has("renamed along", page(VISITOR, pulls ~ "/5"), "<td>+sixth</td>");
	status("alice", "-d", "confirm=on", repos ~ "/alice/renamed/settings/delete");
	create("alice", "renamed", "public=on");
	same("not of the next", status(VISITOR, pulls ~ "/1"), "404");
	push("alice", "alice/renamed", "main", "evil");
	same("numbers start over", propose("alice", "alice/renamed", "evil", "alice/renamed:main"), "303 " ~ pulls ~ "/1");
}
