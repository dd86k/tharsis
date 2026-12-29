/// Issues.
module sections.issues;

import std.algorithm.searching : findSplitAfter, findSplitBefore;
import std.array : replicate;
import std.file : write;
import std.format : format;
import harness;
import sections.pulls : change, local, prepare, propose, pulls, push, repos;

/// Address of the issues of alice/tools.
private string issues;

///
void testIssues()
{
	prepare();
	issues = repos ~ "/alice/tools/issues";
	checkForm();
	checkCreated();
	checkComments();
	checkStates();
	checkEditing();
	checkNumbers();
	checkReferences();
	checkCommits();
	checkSwitch();
	checkDashboard();
	checkPages();
	checkGone();
}

/// Open an issue as user. Its status.
private string open(string user, string title, string repository = "alice/tools")
{
	return status(user, "--data-urlencode", "title=" ~ title, "--data-urlencode", "description=Some *text* <b>",
		format("%s/%s/issues/new", repos, repository));
}

/// Check who gets the form, and what it accepts.
private void checkForm()
{
	string content = page(VISITOR, issues);
	has("no issues", content, "None here");
	has("tab", content, `<a class="active" aria-current="page" href="/repos/alice/tools/issues">Issues</a>`);
	has("button", content, `href="/repos/alice/tools/issues/new"`);
	same("form as visitor", status(VISITOR, issues ~ "/new"),
		format("303 %s/login?next=/repos/alice/tools/issues/new", url));
	same("form as reader", status("carol", issues ~ "/new"), "200");
	same("as visitor", open(VISITOR, "x")[0 .. 3], "303");
	same("from elsewhere", status("carol", "-H", "Origin: http://evil", "-d", "title=x", issues ~ "/new"), "403");
	foreach (string title; ["", " ", "a\nb", "x".replicate(201)])
		same(format("title '%.5s'", title), open("carol", title), "400");
	content = page("carol", "-d", "title=&description=%3Ci%3E", issues ~ "/new");
	has("filled again", content, "&lt;i&gt;</textarea>");
	has("nothing created", page(VISITOR, issues), "None here");

	create("alice", "hidden");
	same("private as visitor", open(VISITOR, "x", "alice/hidden")[0 .. 3], "303");
	same("private as user", open("carol", "x", "alice/hidden"), "404");
	same("empty repository", open("alice", "x", "alice/hidden"), format("303 %s/alice/hidden/issues/1", repos));
	same("its page", status("alice", repos ~ "/alice/hidden/issues/1"), "200");
	same("its page as user", status("carol", repos ~ "/alice/hidden/issues/1"), "404");
	same("comment there as user", status("carol", "-d", "body=x", repos ~ "/alice/hidden/issues/1/comment"), "404");
}

/// Check a new issue.
private void checkCreated()
{
	same("create", open("carol", "My <title>"), "303 " ~ issues ~ "/1");
	string content = page(VISITOR, issues ~ "/1");
	has("title", content, "#1 My &lt;title&gt;</h1>");
	has("state", content, `<span class="label open">open</span>`);
	has("author", content, "carol opened this");
	has("description", content, "Some <em>text</em>");
	lacks("description", content, "<b>\n");
	has("visitor", content, `<a href="/login?next=/repos/alice/tools/issues/1">Log in</a> to comment`);
	lacks("visitor", content, "<textarea");
	content = page(VISITOR, issues);
	has("listed", content, `href="/repos/alice/tools/issues/1">My &lt;title&gt;</a>`);
	has("number", content, "<td>#1</td>");
	has("count", content, "<b>1 open</b>");
	foreach (string number; ["0", "2", "-1", "x", "1x", "99999999999999999999"])
		same("number " ~ number, status("alice", issues ~ "/" ~ number), "404");
	same("HEAD", status(VISITOR, "-I", issues ~ "/1"), "200");
}

/// Check who can comment, and what is accepted.
private void checkComments()
{
	string comment = issues ~ "/1/comment";
	same("as visitor", status(VISITOR, "-d", "body=x", comment)[0 .. 3], "303");
	same("from elsewhere", status("Bob", "-H", "Origin: http://evil", "-d", "body=x", comment), "403");
	foreach (string text; ["", " ", "%00", "%E9"])
		same("text '" ~ text ~ "'", status("Bob", "-d", "body=" ~ text, comment), "400");
	string done = status("Bob", "--data-urlencode", "body=See [it](file) <script>", comment);
	has("comment", done, "303 " ~ issues ~ "/1#event-");
	string content = page(VISITOR, issues ~ "/1");
	has("place", content, `id="` ~ done.findSplitAfter("#")[1] ~ `"`);
	has("author", content, "Bob commented");
	has("link to a file", content, `href="/repos/alice/tools/files?at=HEAD&amp;path=file"`);
	lacks("markup", content, "<script");
}

/// Check closing, and opening again.
private void checkStates()
{
	same("close as visitor", status(VISITOR, "-d", "", issues ~ "/1/close")[0 .. 3], "303");
	same("close as reader", status("Bob", "-d", "", issues ~ "/1/close"), "403");
	lacks("button as reader", page("Bob", issues ~ "/1"), "/issues/1/close");
	has("button as author", page("carol", issues ~ "/1"), `formaction="/repos/alice/tools/issues/1/close"`);
	same("open already", status("carol", "-d", "body=Lost", issues ~ "/1/reopen"), "400");
	lacks("comment of nothing", page("carol", issues ~ "/1"), "Lost");
	same("close as author", status("carol", "-d", "body=Never+mind", issues ~ "/1/close"), "303 " ~ issues ~ "/1");
	same("close again", status("carol", "-d", "", issues ~ "/1/close"), "400");
	string content = page("alice", issues ~ "/1");
	has("state", content, `<span class="label closed">closed</span>`);
	has("comment first", content.findSplitAfter("Never mind")[1], "carol closed this");
	has("button", content, `formaction="/repos/alice/tools/issues/1/reopen"`);
	has("not listed", page(VISITOR, issues), "None here");
	content = page(VISITOR, issues ~ "?state=closed");
	has("listed as closed", content, "/issues/1");
	has("counts", content, "<b>1 closed</b>");
	has("comment on closed", status("Bob", "-d", "body=Still", issues ~ "/1/comment"), "#event-");
	same("open again as owner", status("alice", "-d", "", issues ~ "/1/reopen"), "303 " ~ issues ~ "/1");
	has("opened again", page(VISITOR, issues ~ "/1"), "alice opened this again");
}

/// Check changing the title and description.
private void checkEditing()
{
	string edit = issues ~ "/1/edit";
	same("as reader", status("Bob", "-d", "title=Mine", edit), "403");
	same("without a title", status("carol", "-d", "title=&description=x", edit), "400");
	has("unchanged", page(VISITOR, issues ~ "/1"), "My &lt;title&gt;</h1>");
	same("as author", status("carol", "-d", "title=Better&description=", edit), "303 " ~ issues ~ "/1");
	string content = page(VISITOR, issues ~ "/1");
	has("title", content, "#1 Better</h1>");
	has("description", content, "No description");
	same("as owner", status("alice", "-d", "title=Best&description=Words", edit), "303 " ~ issues ~ "/1");
}

/// Check that issues and pull requests are counted on their own, and look different.
private void checkNumbers()
{
	git(local, "checkout", "-q", "-b", "topic");
	change("one", "first");
	push("Bob", "Bob/tools", "topic");
	same("pull request", propose("Bob", "Bob/tools", "topic", "alice/tools:main"), "303 " ~ pulls ~ "/1");
	same("issue after", open("Bob", "Other"), "303 " ~ issues ~ "/2");
	has("pull request", page(VISITOR, pulls ~ "/1"), "<h1>!1 ");
	has("listed pull request", page(VISITOR, pulls), "<td>!1</td>");
	has("issue", page(VISITOR, issues ~ "/2"), "<h1>#2 Other</h1>");
	string content = page("Bob", url ~ "/");
	has("pull request on the first page", content, `alice/tools</a> !1</td>`);
	has("issue on the first page", content, `alice/tools</a> #2</td>`);
}

/// Check the issues on the first page.
private void checkDashboard()
{
	string panel(string user)
	{
		return page(user, url ~ "/").findSplitAfter("Open issues<")[1].findSplitBefore(`<div class="panel">`)[0];
	}
	string content = panel("alice");
	has("owner", content, `href="/repos/alice/tools/issues/1">Best</a>`);
	has("owner", content, `href="/repos/alice/tools/issues/2">Other</a>`);
	has("private", content, `href="/repos/alice/hidden/issues/1"`);
	lacks("of others", content, "/Bob/tools/issues");
	content = panel("carol");
	has("author", content, "/alice/tools/issues/1");
	lacks("made by others", content, "/alice/tools/issues/2");
	has("admin", panel("root"), "There are no open issues");

	string hidden = repos ~ "/alice/hidden/settings";
	status("alice", "-d", "name=carol&access=read", hidden);
	lacks("reader", panel("carol"), "alice/hidden");
	same("made by a reader", open("carol", "Secret", "alice/hidden"), format("303 %s/alice/hidden/issues/2", repos));
	has("made by a reader", panel("carol"), "Secret");
	string id = page("alice", hidden).between(`name="access-`, `"`)[0];
	status("alice", "-d", format("access-%s=none", id), hidden);
	lacks("not a reader anymore", panel("carol"), "Secret");
}

/// Check that text links to the issues and pull requests it refers to.
private void checkReferences()
{
	enum TEXT = "See #1, !1, #2, #3, !3, and `#1`";
	status("alice", "-d", "", issues ~ "/2/close");
	status("alice", "--data-urlencode", "title=<i>\"A\"", issues ~ "/2/edit");
	status("Bob", "--data-urlencode", "body=" ~ TEXT, issues ~ "/1/comment");
	status("Bob", "--data-urlencode", "body=" ~ TEXT, pulls ~ "/1/comment");
	enum ISSUE = `<a href="/repos/alice/tools/issues/1" title="Best (open)">#1</a>`;
	enum PULL = `<a href="/repos/alice/tools/pulls/1" title="A title (open)">!1</a>`;
	enum CLOSED = `<a href="/repos/alice/tools/issues/2" title="&lt;i&gt;&quot;A&quot; (closed)">#2</a>`;
	foreach (string path; [issues ~ "/1", pulls ~ "/1"])
		has("references", page(VISITOR, path),
			"<p>See " ~ ISSUE ~ ", " ~ PULL ~ ", " ~ CLOSED ~ ", #3, !3, and <code>#1</code></p>");
	status("alice", "-d", "title=Other", issues ~ "/2/edit");
	status("alice", "-d", "", issues ~ "/2/reopen");

	// Only what is there, of this repository
	status("alice", "-d", "", repos ~ "/alice/tools/settings/issues");
	has("references when off", page(VISITOR, pulls ~ "/1"), "<p>See #1, " ~ PULL ~ ", #2, ");
	status("alice", "-d", "issues=on", repos ~ "/alice/tools/settings/issues");
	status("alice", "--data-urlencode", "body=Here #1 and !1", repos ~ "/alice/hidden/issues/1/comment");
	has("references of another repository", page("alice", repos ~ "/alice/hidden/issues/1"),
		`<p>Here <a href="/repos/alice/hidden/issues/1" title="x (open)">#1</a> and !1</p>`);
}

/// Check that commit messages link to the issues and pull requests they refer to.
private void checkCommits()
{
	enum ISSUE = `<a href="/repos/alice/tools/issues/1" title="Best (open)">#1</a>`;
	enum PULL = `<a href="/repos/alice/tools/pulls/1" title="A title (open)">!1</a>`;
	string tools = repos ~ "/alice/tools";
	write(local ~ "/noted", "one\ntwo\n");
	git(local, "add", ".");
	commit(local, "Fix <#1>, see !1 and #9\n\nBody of #1");
	string fix = git(local, "rev-parse", "HEAD");
	// Made before there was an issue
	ok("old commit", finish(start(["git", "-C", local, "commit", "-q", "--allow-empty", "-m", "Old #1"], null,
		["GIT_COMMITTER_DATE": "2020-01-01T00:00:00Z"])));
	push("alice", "alice/tools", "HEAD:refs/heads/notes");

	string link(string words)
	{
		return format(`<a class="subject" href="/repos/alice/tools/changeset/%s">%s</a>`, fix, words);
	}
	string subject = link("Fix &lt;") ~ ISSUE ~ link("&gt;, see ") ~ PULL ~ link(" and #9");
	foreach (string path; ["/changelog?at=notes", "/compare?from=notes&into=main"])
	{
		string content = page(VISITOR, tools ~ path);
		has("commit in " ~ path, content, subject);
		has("old commit in " ~ path, content, ">Old #1</a></td>");
	}
	has("commit", page(VISITOR, tools ~ "/changeset/" ~ fix),
		`message">Fix &lt;` ~ ISSUE ~ "&gt;, see " ~ PULL ~ " and #9\n\nBody of " ~ ISSUE ~ "</pre>");
	has("blame", page(VISITOR, tools ~ "/blame?at=notes&path=noted"),
		`<div class="muted">Fix &lt;` ~ ISSUE ~ "&gt;, see " ~ PULL ~ " and #9</div>");
	push("alice", "alice/tools", fix ~ ":refs/heads/fix");
	has("branch", page(VISITOR, tools ~ "/refs"), `<td class="clip">Fix &lt;` ~ ISSUE ~ "&gt;, see ");

	// Before a pull request is there, its commits are in the fork
	push("Bob", "Bob/tools", fix ~ ":refs/heads/fix");
	has("new pull request", page("Bob", repos ~ "/Bob/tools/pulls/new?from=fix&into=alice/tools:main"),
		ISSUE ~ `<a class="subject" href="/repos/Bob/tools/changeset/` ~ fix);
	lacks("fork", page(VISITOR, repos ~ "/Bob/tools/changelog?at=fix"), "/issues/1");
}

/// Check turning issues on and off, which forks start without.
private void checkSwitch()
{
	string fork = repos ~ "/Bob/tools";
	enum TAB = `/issues">Issues</a>`;
	lacks("tab of a fork", page(VISITOR, fork), TAB);
	lacks("box of a fork", page("Bob", fork ~ "/settings"), `name="issues" checked`);
	same("fork", status("Bob", fork ~ "/issues"), "404");
	same("create in a fork", open("Bob", "x", "Bob/tools"), "404");
	same("turn on", status("Bob", "-d", "issues=on", fork ~ "/settings/issues"),
		format("303 %s/settings?saved=1", fork));
	has("tab when on", page(VISITOR, fork), TAB);
	has("box when on", page("Bob", fork ~ "/settings"), `name="issues" checked`);
	same("fork counts on its own", open("carol", "Fork", "Bob/tools"), format("303 %s/issues/1", fork));

	string choice = repos ~ "/alice/tools/settings/issues";
	same("turn off as visitor", status(VISITOR, "-d", "", choice)[0 .. 3], "303");
	same("turn off as reader", status("carol", "-d", "", choice), "403");
	same("turn off from elsewhere", status("alice", "-H", "Origin: http://evil", "-d", "", choice), "403");
	same("still on", status(VISITOR, issues), "200");
	same("turn off", status("alice", "-d", "", choice), format("303 %s/alice/tools/settings?saved=1", repos));
	lacks("tab when off", page(VISITOR, repos ~ "/alice/tools"), TAB);
	foreach (string path; ["", "/new", "/1"])
		same("off " ~ path, status("alice", issues ~ path), "404");
	same("create when off", open("alice", "x"), "404");
	foreach (string action; ["comment", "close", "edit"])
		same(action ~ " when off", status("alice", "-d", "body=x&title=x", issues ~ "/1/" ~ action), "404");
	foreach (string user; ["alice", "carol"])
		lacks("first page when off", page(user, url ~ "/"), "/alice/tools/issues/");
	same("pull requests stay", status(VISITOR, pulls ~ "/1"), "200");
	status("alice", "-d", "issues=on", choice);
	has("back again", page(VISITOR, issues ~ "/1"), "#1 Best</h1>");
	has("first page again", page("carol", url ~ "/"), "/alice/tools/issues/1");
}

/// Check that long lists have pages.
private void checkPages()
{
	string many = repos ~ "/Bob/tools/issues";
	Program[] opening;
	foreach (size_t i; 0 .. 50)
		opening ~= startStatus("carol", "-d", format("title=Many+%d", i), many ~ "/new");
	foreach (Program program; opening)
		has("many", statusOf(finish(program)), "303 ");
	string content = page(VISITOR, many);
	has("count", content, "<b>51 open</b>");
	has("older", content, `href="/repos/Bob/tools/issues?page=2"`);
	lacks("first page", content, ">Fork</a>");
	content = page(VISITOR, many ~ "?page=2");
	has("second page", content, ">Fork</a>");
	has("newer", content, `href="/repos/Bob/tools/issues?page=1"`);
	lacks("last page", content, "page=3");
}

/// Check what happens to issues when the repository changes.
private void checkGone()
{
	status("alice", "-d", "name=renamed", repos ~ "/alice/tools/settings/rename");
	has("renamed", page(VISITOR, repos ~ "/alice/renamed/issues/1"), "#1 Best</h1>");
	status("alice", "-d", "confirm=on", repos ~ "/alice/renamed/settings/delete");
	create("alice", "renamed", "public=on");
	has("created again", page(VISITOR, repos ~ "/alice/renamed/issues"), "None here");
	same("created again", status(VISITOR, repos ~ "/alice/renamed/issues/1"), "404");
}
