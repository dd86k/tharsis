/// First page, with and without an account.
module sections.dashboard;

import std.algorithm.searching : findSplitAfter, findSplitBefore;
import std.format : format;
import harness;
import sections.pulls : change, local, prepare, propose, pulls, push, repos, waitFor;

/// Heading of the pull requests to review.
private enum WAITING = "Waiting for your review<";
/// Heading of the pull requests someone made.
private enum OWN = "Your open pull requests<";
/// Heading of the repositories.
private enum REPOSITORIES = "Your repositories<";
/// Link to the pull request most checks are about.
private enum LINK = `href="/repos/alice/tools/pulls/1"`;

///
void testDashboard()
{
	prepare();
	checkVisitors();
	checkEmpty();
	checkWaiting();
	checkReviewed();
	checkAccess();
	checkClosed();
}

/// Panel of the dashboard of user below a heading.
private string panel(string user, string heading)
{
	return page(user, url ~ "/").findSplitAfter(heading)[1].findSplitBefore(`<div class="panel">`)[0];
}

/// Give carol access to the public alice/tools.
private void allow(string access)
{
	status("alice", "-d", "public=on&name=carol&access=" ~ access, repos ~ "/alice/tools/settings");
}

/// Check the home page, and that browsers ask again for the first page.
private void checkVisitors()
{
	string content = page(VISITOR, url ~ "/");
	has("home page", content, `id="features"`);
	lacks("home page", content, WAITING);
	has("home page", content, `href="/login"`);
	content = page("alice", url ~ "/about");
	has("home page with an account", content, `id="features"`);
	has("home page with an account", content, `action="/logout"`);
	lacks("home page with an account", content, `href="/login"`);
	has("link to it", page("alice", url ~ "/"), `href="/about"`);
	foreach (string user; [VISITOR, "alice"])
		has("cache for '" ~ user ~ "'", page(user, "-D", "-", "-o", NULL_FILE, url ~ "/"),
			"Cache-Control: private, no-cache");
	same("HEAD", status("alice", "-I", url ~ "/"), "200");
}

/// Check what is there without pull requests.
private void checkEmpty()
{
	has("nothing to review", panel("alice", WAITING), "Nothing is waiting");
	has("nothing open", panel("alice", OWN), "You have no open pull requests");
	string content = panel("alice", REPOSITORIES);
	has("own repository", content, `href="/repos/alice/tools"`);
	lacks("repository of others", content, "Bob/tools");
	has("no repositories", panel("carol", REPOSITORIES), "You have no repositories yet");
}

/// Check who a new pull request waits for.
private void checkWaiting()
{
	git(local, "checkout", "-q", "-b", "topic");
	change("one", "first");
	push("Bob", "Bob/tools", "topic");
	same("create", propose("Bob", "Bob/tools", "topic", "alice/tools:main", "My <title>"), "303 " ~ pulls ~ "/1");
	string content = panel("alice", WAITING);
	has("owner", content, LINK ~ ">My &lt;title&gt;</a>");
	has("owner", content, `<a href="/repos/alice/tools">alice/tools</a> !1`);
	lacks("not made by the owner", panel("alice", OWN), LINK);
	has("author", panel("Bob", OWN), LINK);
	foreach (string user; ["Bob", "carol", "root"])
		lacks("does not wait for " ~ user, panel(user, WAITING), LINK);

	allow("read");
	lacks("reader", panel("carol", WAITING), LINK);
	has("repository of a reader", panel("carol", REPOSITORIES), `href="/repos/alice/tools"`);
	create("alice", "shared");
	status("alice", "-d", "name=carol&access=write", repos ~ "/alice/shared/settings");
	push("alice", "alice/shared", "HEAD~1:refs/heads/main", "HEAD:refs/heads/topic");
	same("within", propose("alice", "alice/shared", "topic", "alice/shared:main"),
		format("303 %s/alice/shared/pulls/1", repos));
	has("who can push", panel("carol", WAITING), `href="/repos/alice/shared/pulls/1"`);
	has("private", panel("carol", REPOSITORIES), "label private");
}

/// Check that a review counts until the next push.
private void checkReviewed()
{
	foreach (string action; ["approve", "reject"])
	{
		status("alice", "-d", "body=Hello", pulls ~ "/1/comment");
		has("commented before " ~ action, panel("alice", WAITING), LINK);
		string head = git(local, "rev-parse", "HEAD");
		has(action, status("alice", "-d", "head=" ~ head, pulls ~ "/1/" ~ action), "303 ");
		lacks("after " ~ action, panel("alice", WAITING), LINK);
		has("still open after " ~ action, panel("Bob", OWN), LINK);
		change(action, "more");
		push("Bob", "Bob/tools", "topic");
		waitFor("caught up", pulls ~ "/1", `name="head" value="` ~ git(local, "rev-parse", "HEAD") ~ `"`);
		has("pushed after " ~ action, panel("alice", WAITING), LINK);
	}
}

/// Check that nothing is told about repositories someone cannot read anymore.
private void checkAccess()
{
	string hidden = repos ~ "/alice/shared";
	push("carol", "alice/shared", "HEAD:refs/heads/other");
	has("create", propose("carol", "alice/shared", "other", "alice/shared:main", "Secret"), "303 ");
	has("member", panel("carol", OWN), "Secret");
	string id = page("alice", hidden ~ "/settings").between(`name="access-`, `"`)[0];
	status("alice", "-d", format("access-%s=none", id), hidden ~ "/settings");
	string content = page("carol", url ~ "/");
	lacks("not a member anymore", content, "Secret");
	lacks("not a member anymore", content, "alice/shared");
}

/// Check that closed ones are gone.
private void checkClosed()
{
	status("Bob", "-d", "", pulls ~ "/1/close");
	lacks("closed for the owner", panel("alice", WAITING), LINK);
	lacks("closed for the author", panel("Bob", OWN), LINK);
}
