/// Changes while someone pushes.
module sections.busy;

import core.thread : Thread;
import core.time : msecs;
import std.file : mkdirRecurse, remove, write;
import std.format : format;
import harness;

///
void testBusy()
{
	serveForge();
	string local = makeLocal();
	create("alice", "busy");
	string repository = data ~ "/repos/alice/busy";
	string busy = url ~ "/repos/alice/busy";
	string settings = busy ~ "/settings";
	string saved = format("303 %s?saved=1", settings);

	// Git waits on branches having a lock file, until that is gone
	git(repository, "config", "core.filesRefLockTimeout", "20000");
	string heads = repository ~ "/refs/heads";
	mkdirRecurse(heads);

	// Wait for a push of what is in local to reach its branch
	void waitForPush()
	{
		// Git takes in the commits just before
		string commit = git(local, "rev-parse", "HEAD");
		if (eventually(() => finish(start(["git", "-C", repository, "cat-file", "-e", commit])).status == 0) == false)
			throw new Exception("the push did not start");
	}

	write(heads ~ "/main.lock", "");
	Program push = start(["git", "-C", local, "push", "-q", remote("alice", "alice/busy"), "HEAD:main"]);
	waitForPush();
	same("rename", status("alice", "-d", "name=x", settings ~ "/rename"), "409");
	same("delete", status("alice", "-d", "confirm=on", settings ~ "/delete"), "409");
	same("delete user", status("root", "-d", "confirm=on", url ~ "/users/alice/delete"), "409");
	same("describe", status("alice", "-d", "description=Busy", settings ~ "/description"), saved);
	same("change access", status("alice", "-d", "public=on", settings), saved);
	same("read", status(VISITOR, busy), "200");
	same("create", status("alice", "-d", "name=idle&branch=main", url ~ "/new"),
		format("303 %s/repos/alice/idle", url));
	same("delete another", status("alice", "-d", "confirm=on", url ~ "/repos/alice/idle/settings/delete"),
		format("303 %s/repos/alice", url));
	remove(heads ~ "/main.lock");
	ok("slow push", finish(push));
	has("slow push arrived", page("alice", busy), "Local change");

	// Git goes on without its client. This one is curl, as git has helpers that would
	// outlive it
	commit(local, "Lost change");
	string command = format("%040d %s refs/heads/gone\0 report-status", 0, git(local, "rev-parse", "HEAD"));
	string pack = run(["git", "-C", local, "pack-objects", "-q", "--stdout", "--revs"], "HEAD\n");
	string request = work ~ "/request";
	write(request, format("%04x%s0000", command.length + 4, command) ~ pack);
	write(heads ~ "/gone.lock", "");
	push = start(curl(VISITOR) ~ ["-u", "alice:password1", "-H", "Content-Type: application/x-git-receive-pack-request",
		"--data-binary", "@" ~ request, busy ~ "/git-receive-pack"]);
	waitForPush();
	stop(push);
	// The server looks for clients that left each second. Less can only miss a bug, not
	// fail
	Thread.sleep(1500.msecs);
	same("delete after a lost client", status("alice", "-d", "confirm=on", settings ~ "/delete"), "409");
	remove(heads ~ "/gone.lock");
	bool arrived = eventually(() => status("alice", busy ~ "/changelog?at=gone") == "200");
	check("lost push arrived", arrived, "it did not");

	// The server lets go a moment after git ends
	string answer;
	eventually(()
	{
		answer = status("alice", "-d", "confirm=on", settings ~ "/delete");
		return answer != "409";
	});
	same("delete after pushing", answer, format("303 %s/repos/alice", url));
}
