/// What git shows after a push, and the first default branch.
module sections.pushes;

import std.format : format;
import harness;

///
void testPushes()
{
	serveForge();
	string local = makeLocal();
	string repos = url ~ "/repos";
	string tools = repos ~ "/alice/tools";
	/// Output of a push as user.
	string push(string user, string repository, string[] refs...)
	{
		return run(["git", "-C", local, "push", "-qf", remote(user, repository)] ~ refs);
	}
	/// Default branch of a repository.
	string head(string repository)
	{
		return git(data ~ "/repos/" ~ repository, "symbolic-ref", "HEAD");
	}

	// The first push decides
	create("alice", "tools", "public=on");
	same("only a tag", push("alice", "alice/tools", "HEAD:refs/tags/v0"), "");
	same("default after a tag", head("alice/tools"), "refs/heads/main");
	string output = push("alice", "alice/tools", "HEAD:refs/heads/trunk");
	has("told about the default", output, "remote: trunk is the default branch now.");
	lacks("no link for the default", output, "/pulls/new");
	same("first default", head("alice/tools"), "refs/heads/trunk");
	has("page of it", page(VISITOR, tools), "Local change");

	create("alice", "usual");
	same("push of the default", push("alice", "alice/usual", "HEAD:refs/heads/main", "HEAD:refs/heads/a"), "");
	same("keeps the default", head("alice/usual"), "refs/heads/main");
	create("alice", "several");
	push("alice", "alice/several", "HEAD:refs/heads/a", "HEAD:refs/heads/master", "HEAD:refs/heads/z");
	same("usual name among several", head("alice/several"), "refs/heads/master");

	// Links
	string link = "remote:   " ~ tools ~ "/pulls/new?from=";
	same("nothing new to merge", push("alice", "alice/tools", "HEAD:refs/heads/main"), "");
	same("later pushes keep the default", head("alice/tools"), "refs/heads/trunk");
	commit(local, "Topic change");
	output = push("alice", "alice/tools", "HEAD:refs/heads/topic");
	has("link", output, link ~ "topic");
	same("page of the link", status("alice", tools ~ "/pulls/new?from=topic"), "200");
	same("same again", push("alice", "alice/tools", "HEAD:refs/heads/topic"), "");
	status("alice", "-d", "from=topic&into=alice/tools:trunk&title=x", tools ~ "/pulls/new");
	commit(local, "Later change");
	output = push("alice", "alice/tools", "HEAD:refs/heads/topic");
	has("link once open", output, "remote:   " ~ tools ~ "/pulls/1");
	lacks("no other link once open", output, "/pulls/new");
	same("deleting", push("alice", "alice/tools", ":refs/heads/topic"), "");
	same("default moves", push("alice", "alice/tools", "HEAD:refs/heads/trunk"), "");
	commit(local, "Many changes");
	same("many branches", push("alice", "alice/tools", "HEAD:refs/heads/1", "HEAD:refs/heads/2",
		"HEAD:refs/heads/3", "HEAD:refs/heads/4"), "");

	// Into another repository, also once that is private
	status("Bob", "-d", "name=tools", tools ~ "/fork");
	check("fork", eventually(() => status("Bob", repos ~ "/Bob/tools") == "200"), "it is not there");
	commit(local, "Fork change");
	push("Bob", "Bob/tools", "HEAD:refs/heads/trunk");
	same("pull request of a fork", status("Bob", "-d", "from=trunk&into=alice/tools:trunk&title=x",
		repos ~ "/Bob/tools/pulls/new"), format("303 %s/pulls/2", tools));
	commit(local, "Another change");
	has("link from a fork", push("Bob", "Bob/tools", "HEAD:refs/heads/trunk"), tools ~ "/pulls/2");
	status("alice", "-d", "x=y", tools ~ "/settings");
	commit(local, "Private change");
	same("no link to a private one", push("Bob", "Bob/tools", "HEAD:refs/heads/trunk"), "");
}
