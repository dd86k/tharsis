/// Packing repositories, removing what they do not use, and emptying the trash.
module sections.cleanup;

import core.thread : Thread;
import core.time : days, MonoTime, msecs, seconds;
import std.algorithm.searching : canFind;
import std.datetime.systime : Clock, SysTime;
import std.file : append, dirEntries, DirEntry, exists, mkdir, readText, remove, setTimes, SpanMode, write;
import std.format : format;
import harness;
import sections.pulls : change, local, prepare, propose, pulls, push, repos, waitFor;

/// Folder of alice/tools on the server.
private string server;

///
void testCleanup()
{
	prepare();
	server = data ~ "/repos/alice/tools";
	checkIdle();
	checkPacking();
	checkRemoving();
	checkInterrupted();
	checkRefused();
	checkTrash();
	checkOff();
	checkBrowsing();
}

/// Start the server again, which starts with a look at all repositories.
private void restart(string[] options...)
{
	stopAll();
	serve(["--data", data] ~ options);
	repos = url ~ "/repos";
	pulls = repos ~ "/alice/tools/pulls";
}

/// Wait until the server told about something.
private void waitForLog(string text)
{
	check(text, eventually(() => serverLog().canFind(text)), "never told");
}

/// Add loose objects that nothing uses.
private void litter(string repository, string name)
{
	string folder = work ~ "/" ~ name;
	mkdir(folder);
	string paths;
	foreach (size_t i; 0 .. 500)
	{
		string path = format("%s/%d", folder, i);
		write(path, format("%s %d", name, i));
		paths ~= path ~ "\n";
	}
	run(["git", "-C", repository, "hash-object", "-w", "--stdin-paths"], paths);
}

/// Set unused objects aside with a time days ago, like cleaning up did it back then.
private void age(string repository, int days)
{
	import std.bitmanip : nativeToBigEndian;
	import std.conv : to;
	import std.file : read;

	git(repository, "repack", "-a", "-d", "-q", "--cruft");
	ubyte[4] time = nativeToBigEndian((Clock.currTime.toUnixTime - days * 24 * 3600).to!uint);
	foreach (DirEntry entry; dirEntries(repository ~ "/objects/pack", "*.mtimes", SpanMode.shallow))
	{
		// Each time has 4 bytes, between a header of 12 and two hashes
		ubyte[] data = cast(ubyte[])read(entry.name);
		for (size_t at = 12; at + 4 + 40 <= data.length; at += 4)
			data[at .. at + 4] = time;
		string path = entry.name;
		remove(path);
		write(path, data);
	}
}

/// True if the server has an object.
private bool isThere(string repository, string object)
{
	return finish(start(["git", "-C", repository, "cat-file", "-e", object])).status == 0;
}

/// Check that repositories without much to do are left alone.
private void checkIdle()
{
	string before = list(server ~ "/objects");
	restart();
	// Goes by name, so Bob is after alice
	litter(data ~ "/repos/Bob/tools", "idle");
	restart();
	waitForLog("Cleaned up Bob/tools");
	lacks("small one", serverLog(), "alice/tools");
	same("small one", list(server ~ "/objects"), before);
}

/// Check that packing loses nothing, not even what nobody uses.
private void checkPacking()
{
	git(local, "checkout", "-q", "-b", "gone");
	change("gone", "gone");
	string gone = git(local, "rev-parse", "HEAD");
	push("alice", "alice/tools", "gone");
	push("alice", "alice/tools", ":gone");
	litter(server, "packing");
	// Written long ago does not mean unused for as long
	SysTime old = Clock.currTime - 100.days;
	foreach (DirEntry entry; dirEntries(server ~ "/objects", SpanMode.depth))
		if (entry.isFile)
			setTimes(entry.name, old, old);
	string refs = git(server, "for-each-ref");
	string stale = server ~ "/objects/pack/tmp_pack_old";
	string recent = server ~ "/objects/pack/tmp_pack_new";
	write(stale, "x");
	setTimes(stale, old, old);
	write(recent, "x");
	restart();
	waitForLog("Cleaned up alice/tools in");
	lacks("nothing removed", serverLog(), "removing old objects");
	same("nothing loose", git(server, "count-objects"), "0 objects, 0 kilobytes");
	same("same refs", git(server, "for-each-ref"), refs);
	check("deleted branch is still there", isThere(server, gone), "it is gone");
	check("leftovers", exists(stale) == false && exists(recent), "wrong ones removed");
	remove(recent);
	restart();
	litter(data ~ "/repos/Bob/tools", "wait");
	restart();
	waitForLog("Cleaned up Bob/tools");
	lacks("not again", serverLog(), "alice/tools");
	check("deleted branch is not old yet", isThere(server, gone), "it is gone");
	ok("intact", "git", "-C", server, "fsck", "--strict");
	ok("clone", "git", "clone", "-q", repos ~ "/alice/tools", work ~ "/packed");
}

/// Check what is removed after weeks, and what pull requests keep.
private void checkRemoving()
{
	string gone = git(local, "rev-parse", "gone");
	git(local, "checkout", "-q", "-B", "topic", "gone~1");
	change("file", "first");
	string first = git(local, "rev-parse", "HEAD");
	push("Bob", "Bob/tools", "topic");
	string pull = pulls ~ "/1";
	same("create", propose("Bob", "Bob/tools", "topic", "alice/tools:main"), "303 " ~ pull);
	status("alice", "-d", "head=" ~ first, pull ~ "/approve");
	string[] rewritten;
	foreach (string text; ["second", "third"])
	{
		git(local, "reset", "-q", "--hard", "HEAD~1");
		change("file", text);
		rewritten ~= git(local, "rev-parse", "HEAD");
		push("Bob", "Bob/tools", "topic");
		waitFor("pushed " ~ text, pulls ~ "/1", "<td>+" ~ text ~ "</td>");
	}
	check("not used by refs", git(server, "for-each-ref").canFind(first) == false, "it is");
	foreach (int weeks; [2, 4])
	{
		age(server, weeks * 7);
		restart();
		if (weeks == 2)
		{
			litter(data ~ "/repos/Bob/tools", "early");
			restart();
			waitForLog("Cleaned up Bob/tools");
			lacks("too early", serverLog(), "alice/tools");
			check("too early", isThere(server, gone), "it is gone");
			continue;
		}
		waitForLog("Cleaned up alice/tools in");
		has("told", serverLog(), "Cleaning up alice/tools, removing old objects");
	}
	check("deleted branch", isThere(server, gone) == false, "it is still there");
	ok("intact", "git", "-C", server, "fsck", "--strict");
	foreach (string commit; first ~ rewritten)
		same("mentioned " ~ commit, status(VISITOR, repos ~ "/alice/tools/changeset/" ~ commit), "200");
	string content = page(VISITOR, pulls ~ "/1");
	has("pull request", content, "<td>+third</td>");
	has("review", content, first);
	string kept = "refs/tharsis/commits/" ~ first;
	has("kept by a ref", git(server, "for-each-ref"), kept);
	lacks("not told to git", run(["git", "ls-remote", repos ~ "/alice/tools"]), "tharsis");
	lacks("not on pages", page(VISITOR, repos ~ "/alice/tools/refs"), "tharsis/commits");
	refused("not fetched", "", "git", "-C", local, "fetch", "-q", repos ~ "/alice/tools", kept);
	refused("not pushed to", "hidden ref", "git", "-C", local, "push", remote("alice", "alice/tools"), "HEAD:" ~ kept);

	// Only what cleaning up saw as unused weeks ago
	litter(server, "fresh");
	string fresh = git(server, "hash-object", work ~ "/fresh/0");
	age(server, 30);
	// Loose object written some days ago
	string writeOld(string text, int age)
	{
		write(work ~ "/old", text);
		string object = git(server, "hash-object", "-w", work ~ "/old");
		SysTime time = Clock.currTime - age.days;
		setTimes(format("%s/objects/%s/%s", server, object[0 .. 2], object[2 .. $]), time, time);
		return object;
	}
	string aside = writeOld("set aside", 10);
	git(server, "repack", "-a", "-d", "-q", "--cruft");
	string later = writeOld("later", 100);
	restart();
	waitForLog("Cleaned up alice/tools in");
	check("old one", isThere(server, fresh) == false, "it is still there");
	check("set aside 10 days ago", isThere(server, aside), "it is gone");
	check("not set aside yet", isThere(server, later), "it is gone");
	has("still kept", git(server, "for-each-ref"), kept);
}

/// Check that cleaning up gives way to everyone else.
private void checkInterrupted()
{
	// Git waits for this file to go
	string lock = server ~ "/packed-refs.lock";
	git(server, "config", "core.packedRefsTimeout", "600000");

	// Start to clean up until it hangs, by removing old objects or only packing
	void hang(string name, bool removing)
	{
		if (removing)
			age(server, 30);
		litter(server, name);
		write(lock, "");
		restart();
		waitForLog(removing ? "Cleaning up alice/tools, removing" : "Cleaning up alice/tools\n");
	}
	string stopped = "Stopped cleaning up alice/tools, as someone needs it";
	void quickly(string name, void delegate() work)
	{
		MonoTime start = MonoTime.currTime;
		work();
		check(name ~ " did not wait", MonoTime.currTime - start < 4.seconds, "it did");
	}

	void checkRename(bool removing)
	{
		hang(format("rename-%s", removing), removing);
		quickly("rename", ()
		{
			has("rename", status("alice", "-d", "name=other", repos ~ "/alice/tools/settings/rename"), "saved=1");
		});
		waitForLog(stopped);
		remove(data ~ "/repos/alice/other/packed-refs.lock");
		has("rename back", status("alice", "-d", "name=tools", repos ~ "/alice/other/settings/rename"), "saved=1");
	}

	git(local, "checkout", "-q", "-B", "next", "gone~1");
	hang("share", false);
	quickly("push", () => push("alice", "alice/tools", "next:refs/heads/more"));
	Thread.sleep(200.msecs);
	lacks("pushes alongside packing", serverLog(), "Stopped");
	remove(lock);
	waitForLog("Cleaned up alice/tools in");
	has("pushed", git(server, "for-each-ref"), "refs/heads/more");
	ok("intact", "git", "-C", server, "fsck", "--strict");
	checkRename(false);

	hang("push", true);
	quickly("push", ()
	{
		same("read", status(VISITOR, repos ~ "/alice/tools"), "200");
		ok("clone", "git", "clone", "-q", repos ~ "/alice/tools", work ~ "/during");
		lacks("reading", serverLog(), "Stopped");
		push("alice", "alice/tools", "next:refs/heads/next");
	});
	waitForLog(stopped);
	waitForLog("Cleaning up alice/tools\n");
	has("pushed", page(VISITOR, repos ~ "/alice/tools/refs"), "next");

	hang("edit", true);
	quickly("describe", ()
	{
		has("describe", status("alice", "-d", "description=x", repos ~ "/alice/tools/settings/description"), "saved=1");
	});
	waitForLog(stopped);
	checkRename(true);
	lacks("no locks left", list(server), "lock");
	ok("still intact", "git", "-C", server, "fsck", "--strict");
	git(server, "config", "--unset", "core.packedRefsTimeout");
}

/// Check that configuration runs no program, and can forbid cleaning up.
private void checkRefused()
{
	string ran = work ~ "/ran";
	string config = readText(server ~ "/config");
	litter(server, "refused");
	age(server, 30);
	foreach (string[2] refusal; [
		[format("[gc]\n\trecentObjectsHook = \"touch '%s'; true\"\n", ran), "gc.recentObjectsHook would run a program"],
		["[extensions]\n\tpreciousObjects = true\n", "extensions.preciousObjects forbids it"]])
	{
		write(server ~ "/config", config ~ refusal[0]);
		restart();
		waitForLog("Not cleaning up alice/tools, as " ~ refusal[1]);
	}
	string hook = server ~ "/hooks/reference-transaction";
	version (Posix)
	{
		import std.conv : octal;
		import std.file : mkdirRecurse, setAttributes;
		mkdirRecurse(server ~ "/hooks");
		write(hook, format("#!/bin/sh\ntouch '%s'\n", ran));
		setAttributes(hook, octal!755);
	}
	write(server ~ "/config", config ~ "[gc]\n\tpruneExpire = now\n");
	restart();
	waitForLog("Cleaned up alice/tools in");
	check("no program ran", exists(ran) == false, "one did");
	write(server ~ "/config", config);
}

/// Name of a folder in the trash for something deleted days ago.
private string trashName(int days)
{
	import core.time : Duration;
	import std.datetime.timezone : UTC;
	SysTime time = Clock.currTime(UTC()) - days.days;
	time.fracSecs = Duration.zero;
	return time.toISOString();
}

/// Check that deleted repositories go after 30 days, and nothing else does.
private void checkTrash()
{
	import std.algorithm.sorting : sort;
	import std.array : array, join;
	import std.algorithm.iteration : map;
	import std.file : mkdirRecurse, rename;
	import std.path : baseName;

	string trash = data ~ "/repos/.trash";
	string[] names()
	{
		return dirEntries(trash, SpanMode.shallow).map!((DirEntry entry) => baseName(entry.name)).array.sort.array;
	}

	create("alice", "doomed");
	git(local, "push", "-q", remote("alice", "alice/doomed"), "HEAD:main");
	string settings = repos ~ "/alice/doomed/settings";
	has("told", page("alice", settings), "within 30 days");
	same("delete", status("alice", "-d", "confirm=on", settings ~ "/delete"), format("303 %s/alice", repos));
	same("one in the trash", format("%d", names().length), "1");
	string deleted = names()[0];
	restart();
	litter(data ~ "/repos/Bob/tools", "trash");
	restart();
	waitForLog("Cleaned up Bob/tools");
	same("just deleted", names().join(" "), deleted);

	// With files that are not for writing, as git makes them, and a link to elsewhere
	string old = trashName(31);
	rename(trash ~ "/" ~ deleted, trash ~ "/" ~ old);
	string outside = work ~ "/outside";
	mkdir(outside);
	write(outside ~ "/file", "x");
	string[] kept = [trashName(29), trashName(29) ~ "-2", trashName(40) ~ "-keep", "notes"];
	string[] removed = [trashName(31) ~ "-2", trashName(400)];
	foreach (string name; kept ~ removed)
		mkdirRecurse(format("%s/%s/alice/tools/objects", trash, name));
	kept ~= trashName(60);
	write(trash ~ "/" ~ kept[$ - 1], "a file");
	version (Posix)
	{
		import std.file : symlink;
		symlink(outside, trash ~ "/" ~ old ~ "/alice/doomed/link");
		kept ~= trashName(50);
		symlink(outside, trash ~ "/" ~ kept[$ - 1]);
	}
	restart();
	foreach (string name; old ~ removed)
		waitForLog(name ~ " for good");
	same("only others stay", names().join(" "), kept.sort.join(" "));
	same("not through links", readText(outside ~ "/file"), "x");
	lacks("no trouble", serverLog(), "Cannot");
	same("others are fine", status(VISITOR, repos ~ "/alice/tools"), "200");
}

/// Check turning it off.
private void checkOff()
{
	string old = data ~ "/repos/.trash/" ~ trashName(90);
	mkdir(old);
	litter(server, "off");
	restart("--no-cleanup");
	Thread.sleep(500.msecs);
	lacks("turned off", serverLog(), "lean");
	check("trash stays", exists(old), "it is gone");
}

/// Check that nothing is removed from folders that are only browsed.
private void checkBrowsing()
{
	string old = data ~ "/repos/.trash/" ~ trashName(80);
	mkdir(old);
	stopAll();
	serve(["--browse", data ~ "/repos"]);
	Thread.sleep(500.msecs);
	check("trash stays when browsing", exists(old), "it is gone");
}
