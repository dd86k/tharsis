/// Comments on lines, and reviews.
module sections.reviewing;

import std.algorithm.searching : canFind, count, endsWith, findSplitAfter;
import std.array : join, replace, replicate, split;
import std.file : mkdir, remove, write;
import std.format : format;
import std.range : iota;
import harness;
import sections.pulls : change, local, prepare, propose, pulls, push, repos, waitFor;

/// Address of the pull request most checks are about.
private string pull;

///
void testReviewing()
{
	prepare();
	pull = pulls ~ "/1";
	checkPicking();
	checkCommenting();
	checkReplies();
	checkFollowing();
	checkLate();
	checkBase();
	checkPaths();
	checkReviews();
	checkEnd();
	checkMoved();
	checkCleaned();
	checkGone();
}

/// Write numbered lines to a file, with some replaced by index.
private void writeLines(string name, string[] before = null, string[size_t] changed = null)
{
	string[] lines = before;
	foreach (size_t i; iota(1, 31))
	{
		string *other = i in changed;
		lines ~= other ? *other : format("line %d", i);
	}
	write(local ~ "/" ~ name, lines.join("\n") ~ "\n");
}

/// Commit everything and push it as the topic branch of Bob/tools.
private void pushTopic(string message)
{
	git(local, "add", "-A");
	commit(local, message);
	push("Bob", "Bob/tools", "HEAD:refs/heads/topic");
}

/// Wait until the pull request is at the current commit.
private void waitForHead()
{
	waitFor("caught up", pull, `name="head" value="` ~ git(local, "rev-parse", "HEAD") ~ `"`);
}

/// Anchor of a file on the page of a pull request.
private string anchorOf(string content, string path)
{
	foreach (string link; content.between(`<td><a href="#`, `</a>`))
		if (link.endsWith(`">` ~ path))
			return link.split(`"`)[0];
	return null;
}

/// Comment as user on a line of a file, as shown now. Its status.
private string say(string user, string address, string path, string line, string text, string seen = null)
{
	string content = page("carol", address);
	string on = line ~ "-" ~ anchorOf(content, path);
	if (seen is null)
	{
		string[] shown = page("carol", address ~ "?on=" ~ on).between(`name="commit" value="`, `"`);
		seen = shown.length ? shown[0] : null;
	}
	return status(user, "--data-urlencode", "body=" ~ text, "-d", format("on=%s&commit=%s", on, seen),
		address ~ "/comment");
}

/// Comments that are below a line of the changes on a page.
private string below(string content, string row)
{
	string rest = content.findSplitAfter(row ~ `</td></tr>`)[1];
	string found;
	while (rest.length > 20 && rest[0 .. 20] == `<tr class="remarks">`)
	{
		string[] parts = rest.between(`<tr class="remarks">`, `</div></td></tr>`);
		if (parts.length == 0)
			break;
		found ~= parts[0];
		rest = rest.findSplitAfter(`</div></td></tr>`)[1];
	}
	return found;
}

/// Check who gets to pick a line, and what that opens.
private void checkPicking()
{
	git(local, "branch", "-q", "-M", "main");
	writeLines("code");
	change("old", "gone\nstays");
	push("alice", "alice/tools", "HEAD:refs/heads/main");
	git(local, "checkout", "-q", "-b", "topic");
	writeLines("code", null, [10: "ten", 20: "twenty <b>"]);
	pushTopic("Change lines");
	same("create", propose("Bob", "Bob/tools", "topic", "alice/tools:main"), "303 " ~ pull);

	string content = page(VISITOR, pull);
	lacks("as visitor", content, `<button form="ask"`);
	lacks("as visitor", content, "Pick a line number");
	content = page("carol", pull);
	string file = anchorOf(content, "code");
	foreach (string line; ["o10", "n10", "n11"])
		has("number " ~ line, content, format(`<button form="ask" name="on" value="%s-%s">%s</button>`, line, file,
			line[1 .. $]));
	lacks("both numbers of the same line", content, `value="o11-`);
	has("form of the numbers", content, `<form id="ask" action="/repos/alice/tools/pulls/1#draft"></form>`);
	foreach (string other; ["/compare?from=main&into=main~1", "/changeset/" ~ git(local, "rev-parse", "HEAD")])
		lacks("numbers of " ~ other, page("Bob", repos ~ "/Bob/tools" ~ other), `form="ask"`);

	same("pick as visitor", status(VISITOR, pull ~ "?on=n10-" ~ file),
		format("303 %s/login?next=/repos/alice/tools/pulls/1%%3Fon%%3Dn10-%s", url, file));
	content = page("carol", pull ~ "?on=n10-" ~ file);
	has("form", below(content, "<td>+ten"), `id="draft"`);
	has("form", below(content, "<td>+ten"), "Comment on line 10");
	same("one form", format("%d", content.count(`id="draft"`)), "1");
	has("form for a deleted line", below(page("carol", pull ~ "?on=o10-" ~ file), "<td>-line 10"), `id="draft"`);
	foreach (string on; ["n1-" ~ file, "o11-" ~ file, "n10-file-0", "x", "n10", "-"])
	{
		same("pick " ~ on, status("carol", pull ~ "?on=" ~ on), "400");
		has("pick " ~ on, page("carol", pull ~ "?on=" ~ on), "The changes do not have this line.");
	}
}

/// Check comments on each kind of line.
private void checkCommenting()
{
	string file = anchorOf(page("carol", pull), "code");
	string head = git(local, "rev-parse", "HEAD");
	string base = git(local, "rev-parse", "HEAD~1");
	string on = format("on=n10-%s&commit=%s&body=x", file, head);
	same("as visitor", status(VISITOR, "-d", on, pull ~ "/comment")[0 .. 3], "303");
	same("from elsewhere", status("carol", "-H", "Origin: http://evil", "-d", on, pull ~ "/comment"), "403");
	lacks("nothing yet", page(VISITOR, pull), "commented");
	foreach (string text; ["", " \r\n", "x".replicate(64 * 1024 + 1)])
	{
		string body = work ~ "/body";
		write(body, format("on=n10-%s&commit=%s&body=%s", file, head, text));
		string content = page("carol", "-d", "@" ~ body, pull ~ "/comment");
		has("bad text", below(content, "<td>+ten"), `class="notice error"`);
	}

	has("added line", say("carol", pull, "code", "n10", "Why **ten**? <script>"), format("303 %s#event-", pull));
	has("deleted line", say("alice", pull, "code", "o10", "Was fine"), "303 ");
	has("unchanged line", say("Bob", pull, "code", "n12", "Look here"), "303 ");
	string content = page(VISITOR, pull);
	has("added line", below(content, "<td>+ten"), "Why <strong>ten</strong>?");
	has("added line", below(content, "<td>+ten"), "<b>carol</b>");
	has("deleted line", below(content, "<td>-line 10"), "Was fine");
	has("unchanged line", below(content, "<td> line 12"), "Look here");
	lacks("escaped", content, "<script>");
	lacks("reply as visitor", content, "Reply</");
	lacks("outdated", content, "outdated");
	string[] links = content.between(`carol commented on <a href="#`, `</a>`);
	same("told above", links.length ? links[0].split(`">`)[1] : null, "code, line 10");
	has("link", content, format(`id="%s"`, links.length ? links[0].split(`"`)[0] : "missing"));

	has("same line", say("alice", pull, "code", "n10", "Because"), "303 ");
	content = page("carol", pull);
	has("same line", below(content, "<td>+ten"), "Because");
	same("same thread", format("%d", below(content, "<td>+ten").count(`class="thread"`)), "1");

	// Only what the page shows can be commented on
	foreach (string line; ["n1", "n99", "o11", "o0", "n0"])
		same("line " ~ line, say("carol", pull, "code", line, "x", line[0] == 'o' ? base : head), "400");
	same("missing file", say("carol", pull, "missing", "n10", "x", head), "400");
	foreach (string seen; ["", "x", "0".replicate(40), git(local, "rev-parse", "HEAD:code")])
	{
		content = page("carol", "-d", format("on=n10-%s&commit=%s&body=kept+text", file, seen), pull ~ "/comment");
		has("seen in " ~ seen, content, "This line just changed");
		has("seen in " ~ seen, content, "kept text</textarea>");
	}
	lacks("none of them", page(VISITOR, pull), "kept text");
}

/// Check answers to comments on lines.
private void checkReplies()
{
	string content = page("carol", pull);
	string[] threads = below(content, "<td>+ten").between(`name="thread" value="`, `"`);
	same("one to answer", format("%d", threads.length), "1");
	string thread = threads.length ? threads[0] : "0";
	string reply = "thread=" ~ thread ~ "&body=";
	same("reply as visitor", status(VISITOR, "-d", reply ~ "x", pull ~ "/comment")[0 .. 3], "303");
	has("reply", status("Bob", "-d", reply ~ "An+answer", pull ~ "/comment"), format("303 %s#event-", pull));
	string found = below(page(VISITOR, pull), "<td>+ten");
	has("reply", found, "An answer");
	check("reply comes last", found.canFind("Because") && found.findSplitAfter("Because")[1].canFind("An answer"),
		"it does not");
	content = page("Bob", "-d", reply, pull ~ "/comment");
	has("empty reply", below(content, "<td>+ten"), "<details open><summary>Reply</summary><p class=\"notice error\"");
	foreach (string bad; ["999", "x", "-1", "99999999999999999999"])
		same("reply to " ~ bad, status("Bob", "-d", "body=x&thread=" ~ bad, pull ~ "/comment"), "404");

	// Threads of a pull request nobody else can read
	create("alice", "hidden");
	push("alice", "alice/hidden", "HEAD~1:refs/heads/main", "HEAD:refs/heads/topic");
	string hidden = repos ~ "/alice/hidden/pulls/1";
	propose("alice", "alice/hidden", "topic", "alice/hidden:main");
	string file = anchorOf(content, "code");
	same("private line", status("Bob", "-d", "body=x&on=n10-" ~ file, hidden ~ "/comment"), "404");
	same("private pick", status("Bob", hidden ~ "?on=n10-" ~ file), "404");
	foreach (string action; ["approve", "reject"])
		same("private " ~ action, status("Bob", "-d", "head=" ~ git(local, "rev-parse", "HEAD"), hidden ~ "/" ~ action),
			"404");
	same("thread of another", status("alice", "-d", reply ~ "x", hidden ~ "/comment"), "404");
}

/// Check that threads follow their lines through pushes.
private void checkFollowing()
{
	string first = git(local, "rev-parse", "HEAD");
	writeLines("code", ["new 1", "new 2"], [10: "ten", 20: "twenty <b>"]);
	pushTopic("Add lines above");
	waitForHead();
	waitFor("told where it is", pull, "code, line 12</a>");
	string content = page(VISITOR, pull);
	has("moved down", below(content, "<td>+ten"), "Because");
	has("unchanged moved down", below(content, "<td> line 12"), "Look here");
	has("deleted stays", below(content, "<td>-line 10"), "Was fine");
	lacks("outdated", content, "outdated");

	mkdir(local ~ "/dir");
	git(local, "mv", "code", "dir/moved");
	writeLines("dir/moved", ["new 2"], [10: "ten", 20: "20"]);
	pushTopic("Rename");
	waitForHead();
	waitFor("told about the name", pull, "dir/moved, line 11</a>");
	content = page(VISITOR, pull);
	has("renamed", below(content, "<td>+ten"), "Because");
	has("deleted keeps the old name", content, "code, line 10</a>");
	has("deleted stays", below(content, "<td>-line 10"), "Was fine");

	writeLines("dir/moved", ["new 2"], [10: "10", 20: "20"]);
	pushTopic("Change the line");
	waitForHead();
	waitFor("outdated", pull, `label outdated`);
	content = page("carol", pull);
	lacks("nothing below", below(content, "<td>+10"), "Because");
	same("one is outdated", format("%d", content.count("label outdated")), "1");
	string[] panels = content.between("dir/moved, line 11 <span class=\"label outdated\">", "<details>");
	string panel = panels.length ? panels[0] : null;
	has("outdated has the line", panel, "<td>+ten</td>");
	has("outdated has lines before", panel, "<td>-line 10</td>");
	foreach (string text; ["Why <strong>ten</strong>?", "Because", "An answer"])
		has("outdated has " ~ text, panel, text);
	string[] threads = content.findSplitAfter("label outdated")[1].between(`name="thread" value="`, `"`);
	has("reply to outdated", status("Bob", "-d", "body=Changed+it&thread=" ~ (threads.length ? threads[0] : "0"),
		pull ~ "/comment"), "303 ");
	has("reply to outdated", page(VISITOR, pull), "Changed it");

	// Rewritten history
	git(local, "checkout", "-q", "-B", "topic", first);
	push("Bob", "Bob/tools", "topic");
	waitForHead();
	waitFor("line is back", pull, "code, line 10</a>");
	content = page(VISITOR, pull);
	lacks("back again", content, "label outdated");
	has("back again", below(content, "<td>+ten"), "Changed it");

	// The line stays, but there are no changes near it
	writeLines("code", null, [25: "end"]);
	pushTopic("Take it back");
	waitForHead();
	waitFor("out of the changes", pull, "label outdated");
	has("line without changes", page(VISITOR, pull), "Look here");
	git(local, "rm", "-q", "code");
	pushTopic("Delete");
	waitForHead();
	has("deleted file", page(VISITOR, pull), "Look here");
	git(local, "checkout", "-q", "-B", "topic", first);
	push("Bob", "Bob/tools", "topic");
	waitForHead();
}

/// Check comments written while someone pushed.
private void checkLate()
{
	string seen = git(local, "rev-parse", "HEAD");
	writeLines("code", ["new"], [10: "ten", 20: "other"]);
	pushTopic("Meanwhile");
	waitForHead();
	has("line moved", say("carol", pull, "code", "n10", "Late but fine", seen), "303 ");
	has("line moved", below(page(VISITOR, pull), "<td>+ten"), "Late but fine");
	string file = anchorOf(page("carol", pull), "code");
	string content = page("carol", "-d", format("on=n20-%s&commit=%s&body=Too+late", file, seen), pull ~ "/comment");
	has("line changed", content, "This line just changed");
	has("line changed", content, "Too late</textarea>");
	lacks("line changed", content, `id="draft"`);
	lacks("line changed", page(VISITOR, pull), "Too late");
}

/// Check that threads on old lines follow the branch to merge into.
private void checkBase()
{
	git(local, "checkout", "-q", "main");
	writeLines("code", ["top"]);
	change("other", "other");
	push("alice", "alice/tools", "HEAD:refs/heads/main");
	waitFor("behind", pull, "It is 1 behind");
	has("still there", below(page(VISITOR, pull), "<td>-line 10"), "Was fine");
	git(local, "checkout", "-q", "topic");
	git(local, "checkout", "-q", "main", "--", "code");
	writeLines("code", ["top"], [10: "ten"]);
	git(local, "add", "-A");
	string tree = git(local, "write-tree");
	string merged = git(local, "commit-tree", "-p", "HEAD", "-p", "main", "-m", "Merge main", tree);
	git(local, "reset", "-q", "--hard", merged);
	push("Bob", "Bob/tools", "topic");
	waitForHead();
	waitFor("told where it is", pull, "code, line 11</a>");
	string content = page(VISITOR, pull);
	has("old line moved", below(content, "<td>-line 10"), "Was fine");
	has("new line moved", below(content, "<td>+ten"), "Late but fine");
	lacks("outdated", content, "label outdated");
}

/// Check files with odd names, and those that come and go.
private void checkPaths()
{
	git(local, "checkout", "-q", "-B", "odd", "main");
	string[] names = ["a b", "é", "<i>&", "sub/x"];
	version (Posix)
		names ~= ["tab\there", "quote\"", "caf\xe9"];
	mkdir(local ~ "/sub");
	foreach (string name; names)
		write(local ~ "/" ~ name, "odd\n");
	git(local, "rm", "-q", "old");
	git(local, "add", "-A");
	commit(local, "Odd names");
	push("Bob", "Bob/tools", "odd");
	string odd = pulls ~ "/2";
	same("create", propose("Bob", "Bob/tools", "odd", "alice/tools:main"), "303 " ~ odd);
	foreach (string name; names)
	{
		string escaped = name.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;");
		has("comment on " ~ name, say("carol", odd, escaped, "n1", "About it"), "303 ");
		has("told about " ~ name, page(VISITOR, odd), `">` ~ escaped ~ ", line 1</a>");
	}
	has("deleted file", say("carol", odd, "old", "o2", "Was needed"), "303 ");
	string content = page(VISITOR, odd);
	has("deleted file", below(content, "<td>-stays"), "Was needed");
	same("all in place", format("%d", content.count("About it")), format("%d", names.length));

	foreach (string name; names)
		write(local ~ "/" ~ name, "above\nodd\n");
	git(local, "add", "-A");
	commit(local, "Above");
	push("Bob", "Bob/tools", "odd");
	waitFor("odd names caught up", odd, "<td>+above</td>");
	waitFor("odd names moved", odd, "sub/x, line 2</a>");
	content = page(VISITOR, odd);
	lacks("odd names", content, "label outdated");
	same("odd names moved", format("%d", content.count(", line 2</a>")), format("%d", names.length + 1));
}

/// Check approving and asking for changes.
private void checkReviews()
{
	string head = git(local, "rev-parse", "topic");
	string seen = "head=" ~ head;
	foreach (string action; ["approve", "reject"])
	{
		string address = pull ~ "/" ~ action;
		has(action ~ " for others", page("carol", pull), `formaction="/repos/alice/tools/pulls/1/` ~ action);
		lacks(action ~ " for the author", page("Bob", pull), "/pulls/1/" ~ action);
		lacks(action ~ " for visitors", page(VISITOR, pull), "/pulls/1/" ~ action);
		same(action ~ " as visitor", status(VISITOR, "-d", seen, address)[0 .. 3], "303");
		same(action ~ " as author", status("Bob", "-d", seen, address), "403");
		same(action ~ " from elsewhere", status("carol", "-H", "Origin: http://evil", "-d", seen, address), "403");
		same(action ~ " by link", status("carol", address ~ "?" ~ seen), "404");
		foreach (string other; ["", "head=" ~ git(local, "rev-parse", "main")])
			same(action ~ " something else", status("carol", "-d", other, address), "400");
	}
	lacks("no reviews", page(VISITOR, pull), ">Reviews</h2>");
	string content = page("carol", "-d", "body=My+reasons", pull ~ "/approve");
	has("changed meanwhile", content, "It just changed, look at it again.");
	has("changed meanwhile", content, "My reasons</textarea>");

	has("reject", status("alice", "-d", seen ~ "&body=Not+*yet*", pull ~ "/reject"), format("303 %s#event-", pull));
	has("approve", status("carol", "-d", seen, pull ~ "/approve"), format("303 %s#event-", pull));
	content = page(VISITOR, pull);
	has("rejected", content, "alice asked for changes to <a class=\"hash\"");
	has("reason", content, "Not <em>yet</em>");
	has("approved", content, "carol approved <a class=\"hash\"");
	string[] reviews = summary(content);
	same("two reviews", format("%d", reviews.length), "2");
	has("rejected", reviews[0], "changes needed</span><b>alice</b>");
	lacks("can push", reviews[0], "cannot push");
	has("approved", reviews[1], "approved</span><b>carol</b>");
	has("cannot push", reviews[1], "(cannot push here)");
	has("still open", content, "label open");
	has("does not block", page("alice", pull), "Merge pull request</button>");

	git(local, "checkout", "-q", "topic");
	change("late", "late");
	push("Bob", "Bob/tools", "topic");
	waitForHead();
	foreach (string review; summary(page(VISITOR, pull)))
		has("older", review, "for an earlier version, <a class=\"hash\" href=\"/repos/alice/tools/changeset/" ~ head);
	same("too late", status("alice", "-d", seen, pull ~ "/approve"), "400");
	status("alice", "-d", "head=" ~ git(local, "rev-parse", "topic"), pull ~ "/approve");
	reviews = summary(page(VISITOR, pull));
	same("only the last of each", format("%d", reviews.length), "2");
	has("changed their mind", reviews[0], "approved</span><b>alice</b>");
	lacks("changed their mind", reviews[0], "earlier version");
}

/// Items in the panel of reviews.
private string[] summary(string content)
{
	string[] panels = content.between(">Reviews</h2>", "</ul>");
	return panels.length ? panels[0].between("<li>", "</li>") : null;
}

/// Check that old lines are followed when merging is first to notice a moved branch.
private void checkMoved()
{
	string moved = pulls ~ "/3";
	git(local, "fetch", "-q", repos ~ "/alice/tools", "main");
	git(local, "checkout", "-q", "-B", "steps", "FETCH_HEAD");
	writeLines("code", ["a", "b"]);
	git(local, "commit", "-qam", "Add above");
	writeLines("code", ["a", "b"], [5: "five"]);
	git(local, "commit", "-qam", "Change below");
	push("Bob", "Bob/tools", "steps");
	same("create", propose("Bob", "Bob/tools", "steps", "alice/tools:main"), "303 " ~ moved);
	string line = page("carol", moved).findSplitAfter("<td>-line 5<")[0].split(`value="o`)[$ - 1].split("-")[0];
	has("comment", say("carol", moved, "code", "o" ~ line, "About five"), "303 ");
	// Without a push, so nobody is told
	git(data ~ "/repos/alice/tools", "update-ref", "refs/heads/main", git(local, "rev-parse", "HEAD~1"));
	same("merge", status("alice", "-d", "head=" ~ git(local, "rev-parse", "HEAD"), moved ~ "/merge"), "303 " ~ moved);
	string content = page(VISITOR, moved);
	has("old line moved", content, "code, line 7</a>");
	has("old line moved", below(content, "<td>-line 5"), "About five");
}

/// Check threads whose commit was cleaned up.
private void checkCleaned()
{
	string cleaned = pulls ~ "/4";
	string server = data ~ "/repos/alice/tools";
	git(local, "fetch", "-q", repos ~ "/alice/tools", "main");
	git(local, "checkout", "-q", "-B", "rewritten", "FETCH_HEAD");
	change("fresh", "first try");
	string first = git(local, "rev-parse", "HEAD");
	push("Bob", "Bob/tools", "rewritten");
	same("create", propose("Bob", "Bob/tools", "rewritten", "alice/tools:main"), "303 " ~ cleaned);
	has("comment", say("carol", cleaned, "fresh", "n1", "Try again"), "303 ");
	write(local ~ "/fresh", "second try\n");
	git(local, "commit", "-qa", "--amend", "-m", "Rewritten");
	push("Bob", "Bob/tools", "rewritten");
	waitFor("rewritten", cleaned, "<td>+second try</td>");
	waitFor("rewritten", cleaned, "label outdated");
	git(server, "gc", "-q", "--prune=now");
	Ended found = finish(start(["git", "-C", server, "cat-file", "-e", first]));
	check("cleaned", found.status != 0, "commit is still there");
	has("still there", page(VISITOR, cleaned), "<td>+first try</td>");
	// Merged before the push that tells, so that both are noticed at once
	change("fresh", "third try");
	git(server, "fetch", "-q", local, "HEAD");
	git(server, "update-ref", "refs/heads/main", git(local, "rev-parse", "HEAD"));
	push("Bob", "Bob/tools", "rewritten");
	waitFor("merged", cleaned, "label merged");
	has("still there", page(VISITOR, cleaned), "Try again");
}

/// Check what is left after merging.
private void checkEnd()
{
	string head = git(local, "rev-parse", "topic");
	same("merge", status("alice", "-d", "head=" ~ head, pull ~ "/merge"), "303 " ~ pull);
	string content = page("carol", pull);
	has("merged", content, "label merged");
	has("keeps comments", below(content, "<td>+ten"), "Late but fine");
	has("keeps comments", below(content, "<td>-line 10"), "Was fine");
	has("keeps reviews", content, ">Reviews</h2>");
	lacks("no more reviews", content, "/approve");
	same("approve merged", status("carol", "-d", "head=" ~ head, pull ~ "/approve"), "400");
	has("comment on merged", say("carol", pull, "code", "n11", "Too bad"), "303 ");
	has("comment on merged", below(page(VISITOR, pull), "<td>+ten"), "Too bad");
}

/// Check what is left of people and repositories.
private void checkGone()
{
	status("root", "-d", "confirm=on", url ~ "/users/carol/delete");
	string content = page(VISITOR, pull);
	has("comment of nobody", below(content, "<td>+ten"), "<b>Someone who left</b>");
	has("review of nobody", content, "Someone who left approved");
	same("counts no more", format("%d", summary(content).length), "1");
	status("alice", "-d", "confirm=on", repos ~ "/alice/tools/settings/delete");
	same("deleted", status("alice", pull), "404");
}
