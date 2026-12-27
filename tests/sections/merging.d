/// Merging pull requests with the button.
module sections.merging;

import std.algorithm.searching : canFind, count, startsWith;
import std.file : append, exists, mkdirRecurse, readText, remove, write;
import std.format : format;
import harness;
import sections.pulls : change, local, prepare, propose, pulls, push, repos, waitFor;

/// Button to merge.
private enum BUTTON = "Merge pull request</button>";
/// Shown when nothing is in the way.
private enum CLEAN = "There are no conflicts with main.";

/// Number of the last pull request.
private size_t last;

///
void testMerging()
{
	prepare();
	last = 0;
	checkWho();
	checkCommit();
	checkConflicts();
	checkObstacles();
	checkPartly();
	checkLeftovers();
	checkNames();
	checkPrograms();
	checkAtOnce();
	checkWorkTree();
}

/// Commit a file on a new branch from the main one of alice/tools, and push it to a
/// repository of user.
private void branch(string user, string repository, string name, string file, string text = "text")
{
	git(local, "fetch", "-q", repos ~ "/alice/tools", "main");
	git(local, "checkout", "-q", "-B", name, "FETCH_HEAD");
	change(file, text);
	push(user, repository, name);
}

/// Create a pull request into the main branch of alice/tools. Its address.
private string open(string user, string source, string from, string title = "A title")
{
	last++;
	string address = format("%s/%d", pulls, last);
	same("create " ~ from, propose(user, source, from, "alice/tools:main", title), "303 " ~ address);
	return address;
}

/// Request to merge what the page of a pull request shows to alice, as user. Its status.
private string merge(string user, string pull)
{
	return status(user, "-d", "head=" ~ shown(pull), pull ~ "/merge");
}

/// Last commit of a pull request, as its button has it.
private string shown(string pull)
{
	string[] heads = between(page("alice", pull), `name="head" value="`, `"`);
	return heads.length ? heads[0] : null;
}

/// Run git in alice/tools on the server.
private string server(string[] arguments...)
{
	return git(data ~ "/repos/alice/tools", arguments);
}

/// Check that merging pull is refused, for a reason that the page shows, and that main
/// stays where it is.
private void checkRefused(string name, string pull, string head, string reason)
{
	string before = server("for-each-ref");
	string content = page("alice", "-d", "head=" ~ head, pull ~ "/merge");
	has(name, content, `<p class="notice error"`);
	has(name, content, reason);
	same(name, status("alice", "-d", "head=" ~ head, pull ~ "/merge"), "400");
	same(name ~ " changes nothing", server("for-each-ref"), before);
}

/// Check who can merge.
private void checkWho()
{
	branch("Bob", "Bob/tools", "topic", "one");
	string pull = open("Bob", "Bob/tools", "topic", "Fix <b> & \"é\"");
	string head = git(local, "rev-parse", "topic");
	same("commit of the button", shown(pull), head);
	has("for the owner", page("alice", pull), CLEAN);
	has("for the author", page("Bob", pull), CLEAN);
	lacks("button for the author", page("Bob", pull), BUTTON);
	foreach (string user; [VISITOR, "carol"])
		lacks("for '" ~ user ~ "'", page(user, pull), CLEAN);
	same("as visitor", merge(VISITOR, pull)[0 .. 3], "303");
	same("as author", merge("Bob", pull), "403");
	same("as another user", merge("carol", pull), "403");
	same("from elsewhere", status("alice", "-H", "Origin: http://evil", "-d", "head=" ~ head, pull ~ "/merge"), "403");
	same("missing", status("alice", "-d", "head=" ~ head, pulls ~ "/9/merge"), "404");
	same("by link", status("alice", pull ~ "/merge?head=" ~ head), "404");

	string settings = repos ~ "/alice/tools/settings";
	status("alice", "-d", "public=on&name=carol&access=read", settings);
	same("as reader", merge("carol", pull), "403");
	has("still open", page(VISITOR, pull), "label open");
	status("alice", "-d", "public=on&name=carol&access=write", settings);
	has("button for members", page("carol", pull), BUTTON);
}

/// Check what merging makes.
private void checkCommit()
{
	string pull = pulls ~ "/1";
	string main = server("rev-parse", "main");
	string head = shown(pull);
	checkRefused("without a commit", pull, "", "It just changed");
	checkRefused("with another commit", pull, main, "It just changed");
	same("merge", merge("carol", pull), "303 " ~ pull);

	// Without waiting, as it is not left to PullSync
	string content = page(VISITOR, pull);
	string made = server("rev-parse", "main");
	has("merged", content, `<span class="label merged">merged</span>`);
	has("merged by", content, "carol merged this as <a class=\"hash\" href=\"/repos/alice/tools/changeset/" ~ made);
	has("keeps its changes", content, "<td>+text</td>");
	has("keeps its count", content, "wants to merge 1 changeset ");
	lacks("no button", page("alice", pull), BUTTON);
	same("parents", server("log", "-1", "--format=%P", "main"), main ~ " " ~ head);
	same("people", server("log", "-1", "--format=%an <%ae> %cn <%ce>", "main"),
		"carol <carol@tharsis> carol <carol@tharsis>");
	same("message", server("log", "-1", "--format=%B", "main"),
		"Merge pull request #1 from Bob/tools:topic\n\nFix <b> & \"é\"\n");
	same("files", server("ls-tree", "--name-only", "main"), "file\none");
	string clone = work ~ "/clone";
	ok("clone", "git", "clone", "-q", repos ~ "/alice/tools", clone);
	same("cloned", readText(clone ~ "/one"), "text\n");
	ok("intact", "git", "-C", data ~ "/repos/alice/tools", "fsck", "--strict");

	foreach (string action; ["merge", "close", "reopen"])
		same(action ~ " again", status("alice", "-d", "head=" ~ head, pull ~ "/" ~ action), "400");
	same("merged once", server("rev-parse", "main"), made);
}

/// Check changes to the same lines, until they are resolved.
private void checkConflicts()
{
	branch("Bob", "Bob/tools", "ours", "<i>", "ours");
	branch("Bob", "Bob/tools", "theirs", "<i>", "theirs");
	string ours = open("Bob", "Bob/tools", "ours");
	string theirs = open("Bob", "Bob/tools", "theirs");
	same("merge the first", merge("alice", ours), "303 " ~ ours);
	foreach (string user; ["alice", "Bob"])
	{
		string content = page(user, theirs);
		has("conflict for " ~ user, content, "There are conflicts");
		has("file for " ~ user, content, "<li>&lt;i&gt;</li>");
		lacks("button for " ~ user, content, BUTTON);
	}
	checkRefused("merge a conflict", theirs, git(local, "rev-parse", "theirs"), "There are conflicts");

	git(local, "fetch", "-q", repos ~ "/alice/tools", "main");
	git(local, "merge", "-q", "-X", "ours", "-m", "Resolve", "FETCH_HEAD");
	push("Bob", "Bob/tools", "theirs");
	waitFor("resolved", theirs, CLEAN);
	same("merge the second", merge("alice", theirs), "303 " ~ theirs);
	same("content", server("show", "main:<i>"), "theirs");
}

/// Check what else can be in the way.
private void checkObstacles()
{
	branch("alice", "alice/tools", "feature", "two");
	string pull = open("alice", "alice/tools", "feature");
	string head = git(local, "rev-parse", "feature");
	string main = server("rev-parse", "main");

	// Pushed to after looking at it
	change("two", "more");
	push("alice", "alice/tools", "feature");
	waitFor("pushed to", pull, "<td>+more</td>");
	checkRefused("not what was seen", pull, head, "It just changed");
	head = shown(pull);

	push("alice", "alice/tools", main ~ ":refs/heads/feature");
	waitFor("taken back", pull, "There is nothing to merge.");
	lacks("button for nothing", page("alice", pull), BUTTON);
	checkRefused("merge nothing", pull, main, "There is nothing to merge.");
	push("alice", "alice/tools", "feature");
	waitFor("back again", pull, BUTTON);

	status("alice", "-d", "branch=main", repos ~ "/alice/tools/settings/branches/unprotect");
	server("config", "receive.denyDeleteCurrent", "ignore");
	push("alice", "alice/tools", ":main");
	has("gone", page("alice", pull), "The branch to merge into is gone.");
	checkRefused("merge into nothing", pull, head, "The branch to merge into is gone.");

	git(local, "checkout", "-q", "--orphan", "other");
	change("two", "unrelated");
	push("alice", "alice/tools", "other:main");
	has("unrelated", page("alice", pull), "no history in common anymore");
	checkRefused("merge unrelated", pull, head, "no history in common anymore");

	push("alice", "alice/tools", main ~ ":refs/heads/main");
	same("close", status("alice", "-d", "", pull ~ "/close"), "303 " ~ pull);
	lacks("closed", page("alice", pull), BUTTON);
	checkRefused("merge closed", pull, head, "It is not open anymore.");
	status("alice", "-d", "", pull ~ "/reopen");
	same("merge after all", merge("alice", pull), "303 " ~ pull);
	same("message within", server("log", "-1", "--format=%s", "main"),
		format("Merge pull request #%d from feature", last));
}

/// Check a merge when the branch already has some of the commits, which nothing told
/// Tharsis about.
private void checkPartly()
{
	branch("alice", "alice/tools", "partly", "five");
	string first = git(local, "rev-parse", "HEAD");
	change("six", "text");
	push("alice", "alice/tools", "partly");
	string pull = open("alice", "alice/tools", "partly");
	has("both", page(VISITOR, pull), "wants to merge 2 changesets");
	server("update-ref", "refs/heads/main", first);
	same("merge the rest", merge("alice", pull), "303 " ~ pull);
	has("only the rest", page(VISITOR, pull), "wants to merge 1 changeset ");
}

/// Check deleting branches once they are merged.
private void checkLeftovers()
{
	enum DELETE = "Delete branch</button>";
	string send(string user, string pull)
	{
		return status(user, "-d", "", pull ~ "/delete-branch");
	}

	branch("Bob", "Bob/tools", "leftover", "leftover");
	string pull = open("Bob", "Bob/tools", "leftover");
	lacks("delete while open", page("Bob", pull), DELETE);
	same("delete while open", send("Bob", pull), "400");
	merge("alice", pull);
	has("button for who can push", page("Bob", pull), DELETE);
	foreach (string user; ["alice", VISITOR])
		lacks("button for '" ~ user ~ "'", page(user, pull), DELETE);
	same("delete as visitor", send(VISITOR, pull)[0 .. 3], "303");
	same("delete that of another", send("alice", pull), "403");
	same("delete from elsewhere", status("Bob", "-H", "Origin: http://evil", "-d", "", pull ~ "/delete-branch"), "403");
	string fork = data ~ "/repos/Bob/tools";
	has("still there", git(fork, "for-each-ref"), "refs/heads/leftover\n");
	same("delete", send("Bob", pull), "303 " ~ pull);
	lacks("deleted", git(fork, "for-each-ref"), "refs/heads/leftover\n");
	string content = page("Bob", pull);
	lacks("button once deleted", content, DELETE);
	has("keeps its changes", content, "<td>+text</td>");
	same("delete again", send("Bob", pull), "400");

	// Moved on, or needed by another
	branch("alice", "alice/tools", "reused", "reused");
	pull = open("alice", "alice/tools", "reused");
	merge("alice", pull);
	string head = git(local, "rev-parse", "HEAD");
	change("reused", "more");
	push("alice", "alice/tools", "reused");
	lacks("button once it moved", page("alice", pull), DELETE);
	same("delete once it moved", send("alice", pull), "400");
	push("alice", "alice/tools", head ~ ":refs/heads/reused");
	has("button once it is back", page("alice", pull), DELETE);
	branch("alice", "alice/tools", "onto", "onto");
	last++;
	string onto = format("%s/%d", pulls, last);
	same("create onto", propose("alice", "alice/tools", "onto", "alice/tools:reused"), "303 " ~ onto);
	lacks("button when needed", page("alice", pull), DELETE);
	same("delete when needed", send("alice", pull), "400");
	status("alice", "-d", "", onto ~ "/close");
	server("symbolic-ref", "HEAD", "refs/heads/reused");
	lacks("button for the default", page("alice", pull), DELETE);
	server("symbolic-ref", "HEAD", "refs/heads/main");
	same("delete within", send("alice", pull), "303 " ~ pull);
}

/// Check that commits do not name private repositories.
private void checkNames()
{
	status("Bob", "-d", "x=y", repos ~ "/Bob/tools/settings");
	branch("Bob", "Bob/tools", "secret", "three");
	string pull = open("Bob", "Bob/tools", "secret");
	same("merge a private source", merge("alice", pull), "303 " ~ pull);
	same("private source", server("log", "-1", "--format=%B", "main"),
		format("Merge pull request #%d from secret\n\nA title\n", last));
	branch("Bob", "Bob/tools", "deleted", "four");
	pull = open("Bob", "Bob/tools", "deleted");
	status("Bob", "-d", "confirm=on", repos ~ "/Bob/tools/settings/delete");
	same("merge a deleted source", merge("alice", pull), "303 " ~ pull);
	same("deleted source", server("log", "-1", "--format=%s", "main"),
		format("Merge pull request #%d from deleted", last));
}

/// Check that nothing in a repository makes git run programs when merging.
private void checkPrograms()
{
	string repository = data ~ "/repos/alice/tools";
	string config = readText(repository ~ "/config");
	string ran = work ~ "/ran";
	string program = work ~ "/program";
	write(program, format("#!/bin/sh\necho \"$0 $*\" >> \"%s\"\nexit 1\n", ran));
	mkdirRecurse(repository ~ "/hooks");
	string hook = repository ~ "/hooks/reference-transaction";
	write(hook, readText(program));
	version (Posix)
	{
		import std.conv : octal;
		import std.file : setAttributes;
		foreach (string path; [program, hook])
			setAttributes(path, octal!755);
	}
	mkdirRecurse(repository ~ "/info");
	append(repository ~ "/config", format("[hook \"x\"]\n\tevent = reference-transaction\n\tcommand = %1$s hook\n"~
		"[merge \"a.b=c\"]\n\tdriver = %1$s driver\n[merge]\n\trenormalize = true\n"~
		"[filter \"x\"]\n\tclean = %1$s clean\n\tsmudge = %1$s smudge\n\trequired = true\n"~
		"[commit]\n\tgpgSign = true\n[gpg]\n\tprogram = %1$s\n[i18n]\n\tcommitEncoding = latin1\n", program));

	// Only files changed on both sides need a driver
	enum LINES = "1\n2\n3\n4\n5\n6\n7\n8";
	branch("alice", "alice/tools", "lines", "lines", LINES);
	string pull = open("alice", "alice/tools", "lines", "Café");
	write(repository ~ "/info/attributes", "* filter=x\n");
	same("merge with programs", merge("alice", pull), "303 " ~ pull);
	lacks("encoding", server("cat-file", "commit", "main"), "encoding");
	branch("alice", "alice/tools", "start", "lines", "0\n" ~ LINES);
	branch("alice", "alice/tools", "end", "lines", LINES ~ "\n9");
	string start = open("alice", "alice/tools", "start");
	string end = open("alice", "alice/tools", "end");
	same("merge the start", merge("alice", start), "303 " ~ start);

	write(repository ~ "/info/attributes", "* filter=x merge=a.b=c\n");
	has("driver", page("alice", end), "There are conflicts");
	checkRefused("merge with a driver", end, git(local, "rev-parse", "end"), "There are conflicts");
	write(repository ~ "/info/attributes", "* filter=x\n");
	same("merge both", merge("alice", end), "303 " ~ end);
	same("both", server("show", "main:lines"), "0\n" ~ LINES ~ "\n9");
	check("no program ran", exists(ran) == false, exists(ran) ? readText(ran) : null);
	write(repository ~ "/config", config);
	remove(hook);
}

/// Check merges next to others, and next to pushes.
private void checkAtOnce()
{
	enum size_t COUNT = 6;

	// The same one, like from clicking twice
	branch("alice", "alice/tools", "double", "double");
	string pull = open("alice", "alice/tools", "double");
	// Has the same commit
	string twin = format("%s/%d", pulls, ++last);
	push("alice", "alice/tools", "double:refs/heads/twin");
	same("create twin", propose("alice", "alice/tools", "twin", "alice/tools:main"), "303 " ~ twin);
	string data = "head=" ~ shown(pull);
	string before = server("rev-parse", "main");
	Program[] clicks;
	foreach (size_t i; 0 .. COUNT)
		clicks ~= startStatus("alice", "-d", data, pull ~ "/merge");
	string answers;
	foreach (Program click; clicks)
	{
		string answer = statusOf(finish(click));
		check("click", answer.startsWith("303") || answer == "400", answer);
		answers ~= answer ~ "\n";
	}
	sameCount("clicks accepted", answers, "303", 1);
	same("merged once", server("rev-parse", "main^1"), before);
	sameCount("told once", page(VISITOR, pull), "merged this", 1);
	waitFor("twin is merged too", twin, "This was merged");

	// Two that have nothing to do with each other
	string[] pair;
	foreach (string name; ["left", "right"])
	{
		branch("alice", "alice/tools", name, name);
		pair ~= open("alice", "alice/tools", name);
	}
	string[] seen = [shown(pair[0]), shown(pair[1])];
	Program[2] both;
	foreach (size_t i, string address; pair)
		both[i] = startStatus("alice", "-d", "head=" ~ seen[i], address ~ "/merge");
	foreach (size_t i, string address; pair)
		same("two at once", statusOf(finish(both[i])), "303 " ~ address);

	// Different ones, while someone pushes to the same branch
	string[] waiting;
	foreach (size_t i; 0 .. COUNT)
	{
		string name = format("many-%d", i);
		branch("alice", "alice/tools", name, name);
		waiting ~= open("alice", "alice/tools", name);
	}
	string[] heads;
	foreach (string address; waiting)
		heads ~= shown(address);
	string[] pushed;
	foreach (size_t i, string address; waiting)
	{
		git(local, "fetch", "-q", repos ~ "/alice/tools", "main");
		git(local, "checkout", "-q", "--detach", "FETCH_HEAD");
		string name = format("pushed-%d", i);
		change(name, "text");
		Program merging = startStatus("alice", "-d", "head=" ~ heads[i], address ~ "/merge");
		Program other = startStatus("alice", "-d", "head=" ~ heads[($ - 1) - i], waiting[($ - 1) - i] ~ "/merge");
		Ended push = finish(start(["git", "-C", local, "push", "-q", remote("alice", "alice/tools"),
			"HEAD:main"]));
		if (push.status == 0)
			pushed ~= name;
		finish(merging);
		finish(other);
	}
	// Those that a push was in the way of
	foreach (size_t i, string address; waiting)
	{
		if (page(VISITOR, address).canFind("label merged") == false)
			same("merge later", merge("alice", address), "303 " ~ address);
	}
	string files = "\n" ~ server("ls-tree", "--name-only", "main") ~ "\n";
	foreach (size_t i; 0 .. COUNT)
	{
		has("nothing lost by merging", files, format("\nmany-%d\n", i));
		sameCount("each merged once", server("log", "--format=%s", "main") ~ "\n", format("from many-%d\n", i), 1);
	}
	foreach (string name; pushed)
		has("nothing lost by pushing", files, "\n" ~ name ~ "\n");
}

/// Check that files on the server are not left behind.
private void checkWorkTree()
{
	branch("alice", "alice/tools", "last", "last");
	string pull = open("alice", "alice/tools", "last");
	string tree = work ~ "/tree";
	server("worktree", "add", "-q", tree, "main");
	checkRefused("merge into a work tree", pull, shown(pull), "checked out on the server");
	server("worktree", "remove", tree);
	same("merge without a work tree", merge("alice", pull), "303 " ~ pull);
}

/// Check that text has part as many times as expected.
private void sameCount(string name, string text, string part, size_t expected)
{
	same(name, format("%d", text.count(part)), format("%d", expected));
}
