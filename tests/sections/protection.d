/// Protected branches, which pushes cannot delete or rewrite.
module sections.protection;

import std.format : format;
import harness;

///
void testProtection()
{
	serveForge();
	string local = makeLocal();
	string tools = url ~ "/repos/alice/tools";
	string settings = tools ~ "/settings";
	string saved = format("303 %s?saved=1", settings);
	string disk = data ~ "/repos/alice/tools";
	string origin = remote("alice", "alice/tools");
	/// Status of a form about branches sent as alice.
	string send(string action, string fields)
	{
		return status("alice", "-d", fields, settings ~ "/branches/" ~ action);
	}
	/// Push that has to work.
	void push(string name, string[] refs...)
	{
		ok(name, ["git", "-C", local, "push", "-qf", origin] ~ refs);
	}
	/// Push that the hook has to refuse, telling why.
	void refuse(string name, string reason, string[] refs...)
	{
		refused(name, "remote: " ~ reason, ["git", "-C", local, "push", "-f", origin] ~ refs);
	}
	/// Commit of a branch or tag on the server.
	string tip(string name)
	{
		return git(disk, "rev-parse", "--verify", name);
	}

	enum string REWRITE = "%s is protected, so its history cannot be rewritten.";
	enum string DELETE = "%s is protected, so it cannot be deleted.";
	create("alice", "tools", "public=on");
	string first = git(local, "rev-parse", "HEAD");
	commit(local, "Second");
	string second = git(local, "rev-parse", "HEAD");
	string other = git(local, "commit-tree", "-m", "Other", "HEAD^{tree}");

	// The default branch, from the start
	push("first push", "HEAD:refs/heads/main", "HEAD:refs/heads/topic");
	refuse("rewind default", format(REWRITE, "main"), first ~ ":refs/heads/main");
	refuse("replace default", format(REWRITE, "main"), other ~ ":refs/heads/main");
	refuse("told what to do", "The owner of the repository can change that", first ~ ":refs/heads/main");
	refuse("delete default", "error: By default, deleting the current branch is denied", ":refs/heads/main");
	git(disk, "config", "receive.denyDeleteCurrent", "ignore");
	refuse("delete default where git allows it", format(DELETE, "main"), ":refs/heads/main");
	same("default stays", tip("refs/heads/main"), second);
	commit(local, "Third");
	string third = git(local, "rev-parse", "HEAD");
	push("add to default", "HEAD:refs/heads/main");
	same("default moved", tip("refs/heads/main"), third);

	// Only what is protected
	push("rewrite another", other ~ ":refs/heads/topic");
	refuse("one of several", format(REWRITE, "main"), other ~ ":refs/heads/main", first ~ ":refs/heads/topic");
	same("others go through", tip("refs/heads/topic"), first);
	push("tags of that name", first ~ ":refs/tags/main", first ~ ":refs/tags/refs/heads/main");
	push("rewrite tags", other ~ ":refs/tags/main", other ~ ":refs/tags/refs/heads/main");
	push("delete tags", ":refs/tags/main", ":refs/tags/refs/heads/main");
	push("longer names", "HEAD:refs/heads/main2", "HEAD:refs/heads/x/main", "HEAD:refs/heads/refs/heads/main");
	push("rewrite longer names", other ~ ":refs/heads/main2", other ~ ":refs/heads/x/main",
		other ~ ":refs/heads/refs/heads/main");
	push("delete longer names", ":refs/heads/main2", ":refs/heads/x/main", ":refs/heads/refs/heads/main");

	// History that only looks like it goes on
	push("other history", other ~ ":refs/heads/fake");
	git(disk, "replace", "--graft", other, third);
	refuse("replaced commit", format(REWRITE, "main"), other ~ ":refs/heads/main");
	git(disk, "replace", "-d", other);

	// Settings
	string content = page("alice", settings);
	has("default is listed", content, `name="branch" value="main"><button class="button">Stop protecting`);
	lacks("topic is not listed", content, `name="branch" value="topic"`);
	foreach (string branch; ["", "gone", "refs/heads/topic"])
	{
		same(format("protect '%s'", branch), send("protect", "branch=" ~ branch), "400");
		same(format("unprotect '%s'", branch), send("unprotect", "branch=" ~ branch), "400");
	}
	same("protect", send("protect", "branch=topic"), saved);
	same("protect again", send("protect", "branch=topic"), saved);
	has("topic is listed", page("alice", settings), `name="branch" value="topic"`);
	refuse("rewrite protected", format(REWRITE, "topic"), other ~ ":refs/heads/topic");
	refuse("delete protected", format(DELETE, "topic"), ":refs/heads/topic");
	push("add to protected", second ~ ":refs/heads/topic");
	same("delete protected in the settings", send("delete", "branch=topic&confirm=on"), "400");
	same("it stays", tip("refs/heads/topic"), second);

	// Rules follow names
	same("rename", send("rename", "branch=topic&name=release/1"), saved);
	refuse("rewrite renamed", format(REWRITE, "release/1"), other ~ ":refs/heads/release/1");
	push("rewrite one of the old name", second ~ ":refs/heads/topic");
	push("rewrite it again", other ~ ":refs/heads/topic");
	same("rename the repository", status("alice", "-d", "name=kit", settings ~ "/rename"),
		format("303 %s/repos/alice/kit/settings?saved=1", url));
	refused("rewrite in a renamed one", format(REWRITE, "release/1"), "git", "-C", local, "push", "-f",
		remote("alice", "alice/kit"), other ~ ":refs/heads/release/1");
	status("alice", "-d", "name=tools", url ~ "/repos/alice/kit/settings/rename");

	// Nobody deletes it after merging
	commit(local, "Fix");
	push("fix", "HEAD:refs/heads/release/1");
	string pull = tools ~ "/pulls/1";
	status("alice", "-d", "from=release/1&into=alice/tools:main&title=x", tools ~ "/pulls/new");
	string head = git(local, "rev-parse", "HEAD");
	same("merge into protected", status("alice", "-d", "head=" ~ head, pull ~ "/merge"), "303 " ~ pull);
	lacks("no button", page("alice", pull), "/delete-branch");
	same("delete after merging", status("alice", "-d", "", pull ~ "/delete-branch"), "400");
	same("stop protecting", send("unprotect", "branch=release/1"), saved);
	has("button once unprotected", page("alice", pull), "/delete-branch");
	push("rewrite unprotected", other ~ ":refs/heads/release/1");

	// The default goes with HEAD, unless told otherwise
	same("another default", send("default", "branch=topic"), saved);
	refuse("rewrite the new default", format(REWRITE, "topic"), second ~ ":refs/heads/topic");
	push("rewrite the old default", second ~ ":refs/heads/main");
	same("stop protecting the default", send("unprotect", "branch=topic"), saved);
	push("rewrite unprotected default", second ~ ":refs/heads/topic");
	same("protect the default", send("protect", "branch=topic"), saved);
	refuse("rewrite default again", format(REWRITE, "topic"), other ~ ":refs/heads/topic");

	// Protected, but gone on the disk
	send("protect", "branch=main");
	git(disk, "update-ref", "-d", "refs/heads/main");
	has("gone is listed", page("alice", settings), `name="branch" value="main"`);
	push("create it again", "HEAD:refs/heads/main");
	git(disk, "update-ref", "-d", "refs/heads/main");
	same("stop protecting one that is gone", send("unprotect", "branch=main"), saved);
	lacks("not listed after", page("alice", settings), `name="branch" value="main"`);
}
