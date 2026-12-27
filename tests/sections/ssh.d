/// Keys, and Git over SSH. Does what sshd would, which needs root.
module sections.ssh;

import std.file : exists, mkdirRecurse, readText, remove, write;
import std.format : format;
import std.string : chomp, split;
import std.algorithm.searching : canFind;
import harness;

/// Address given to the server.
private enum HOST = "ssh://git@example.org:2222";
/// Address of the pages given to the server.
private enum WEB = "https://example.org";

///
void testSsh()
{
	version (Posix)
	{
		// Quoted in the line for sshd, the shell, and here
		data = work ~ "/da'ta";
		copyFolder(top ~ "/data", data);
		serve("--data", data, "--ssh-url", HOST, "--web-url", WEB, "--max-push", "1");
		foreach (string user; ["root", "alice", "Bob", "carol"])
			login(user);
		testKeys();
		testGit();
	}
}

version (Posix):
private:

/// Make a key pair called name. Its public part.
string makeKey(string name, string[] options...)
{
	string path = work ~ "/" ~ name;
	run(["ssh-keygen", "-q", "-N", "", "-C", name ~ "@home", "-f", path] ~ options);
	return readText(path ~ ".pub").chomp;
}

/// Add a key as user. Status.
string addKey(string user, string key)
{
	return status(user, "--data-urlencode", "key=" ~ key, url ~ "/account/keys");
}

/// What sshd gets for a public key.
string lookUp(string key)
{
	return run([binary, "--data", data, "--ssh-key", key.split(" ")[1]]).chomp;
}

/// Script acting as ssh with a public key.
string makeSsh(string name, string key)
{
	import std.array : replace;
	string line = lookUp(key);
	string command = line.between(`command="`, `" ssh-`)[0].replace(`\"`, `"`);
	string path = work ~ "/" ~ name ~ ".sh";
	write(path, "for last; do :; done\nSSH_ORIGINAL_COMMAND=\"$last\"\nexport SSH_ORIGINAL_COMMAND\nexec " ~
		command ~ "\n");
	return path;
}

/// Start git using a script of makeSsh.
Program startGit(string ssh, string[] arguments...)
{
	return start(["git", "-c", "protocol.version=2"] ~ arguments, null,
		["GIT_SSH_COMMAND": "sh " ~ ssh, "GIT_SSH_VARIANT": "ssh"]);
}

/// Pages to manage keys, and what sshd is told.
void testKeys()
{
	string account = url ~ "/account";
	string added = format("303 %s#keys", account);
	string alice = makeKey("alice-key", "-t", "ed25519");
	string fingerprint = run(["ssh-keygen", "-l", "-f", work ~ "/alice-key.pub"]).split(" ")[1];
	same("unknown key", lookUp(alice), "");
	same("add as visitor", addKey(VISITOR, alice), format("303 %s/login?next=/repos", url));
	same("add from elsewhere", status("alice", "-H", "Origin: http://evil", "--data-urlencode", "key=" ~ alice,
		account ~ "/keys"), "403");
	foreach (string bad; ["", "nope", `command="id" ` ~ alice, alice ~ "\n" ~ alice, readText(work ~ "/alice-key"),
		makeKey("weak", "-t", "rsa", "-b", "1024")])
		same(format("add '%.20s'", bad), addKey("alice", bad), "400");
	same("still unknown", lookUp(alice), "");
	same("add", addKey("alice", alice ~ " <b>"), added);
	same("add again", addKey("alice", alice), "400");
	same("add that of another", addKey("Bob", alice), "400");
	string content = page("alice", account);
	has("label", content, "alice-key@home &lt;b&gt;");
	has("fingerprint", content, fingerprint);
	lacks("keys of others", page("Bob", account), fingerprint);

	string line = lookUp(alice);
	has("restricted", line, `restrict,command="`);
	check("key in line", line.split(" ")[$ - 1] == alice.split(" ")[1], line);
	same("not a key", run([binary, "--data", data, "--ssh-key", "AAAA"]), "");
	foreach (string type; ["rsa", "ecdsa"])
		same("add " ~ type, addKey("carol", makeKey(type, "-t", type)), added);

	string id = content.between("/account/keys/", "/delete")[0];
	string removal = format("%s/keys/%s/delete", account, id);
	same("remove that of another", status("Bob", "-d", "", removal), "404");
	same("remove nonsense", status("alice", "-d", "", account ~ "/keys/x/delete"), "404");
	same("remove", status("alice", "-d", "", removal), added);
	same("removed", lookUp(alice), "");
	refused("session of removed", "key was removed", "env", "SSH_ORIGINAL_COMMAND=git-upload-pack 'alice/x'",
		binary, "--data", data, "--ssh-session", id);
}

/// Cloning and pushing.
void testGit()
{
	string local = makeLocal();
	string repos = url ~ "/repos";
	create("alice", "tools");
	string tools = repos ~ "/alice/tools";
	string remote = HOST ~ "/alice/tools";
	string aliceKey = readText(work ~ "/alice-key.pub").chomp;
	string bobKey = makeKey("bob-key", "-t", "ed25519");
	addKey("alice", aliceKey);
	addKey("Bob", bobKey);
	string alice = makeSsh("alice", aliceKey);
	string bob = makeSsh("bob", bobKey);
	has("SSH URL", page("alice", tools), remote);

	Ended first = finish(startGit(alice, "-C", local, "push", "-q", remote, "HEAD:trunk"));
	ok("push", first);
	has("told about the default", first.output, "remote: trunk is the default branch now.");
	same("first default", git(data ~ "/repos/alice/tools", "symbolic-ref", "HEAD"), "refs/heads/trunk");
	same("rename it", status("alice", "-d", "branch=trunk&name=main", tools ~ "/settings/branches/rename"),
		format("303 %s/settings?saved=1", tools));
	has("pushed", page("alice", tools), "Local change");
	ok("clone", finish(startGit(alice, "clone", "-q", remote, work ~ "/clone")));
	same("cloned", git(work ~ "/clone", "rev-parse", "HEAD"), git(local, "rev-parse", "HEAD"));

	void fails(string name, string part, string ssh, string[] arguments...)
	{
		Ended ended = finish(startGit(ssh, arguments));
		check(name, ended.status != 0, "was accepted");
		has(name, ended.output, part);
	}
	fails("clone private", "not found", bob, "ls-remote", remote);
	fails("clone missing", "not found", alice, "ls-remote", HOST ~ "/alice/missing");
	fails("clone outside", "not found", alice, "ls-remote", HOST ~ "/alice/../alice/tools");
	status("alice", "-d", "public=on", tools ~ "/settings");
	ok("read public", finish(startGit(bob, "ls-remote", remote)));
	fails("push as reader", "not push", bob, "-C", local, "push", remote, "HEAD:bob");
	lacks("SSH URL as visitor", page(VISITOR, tools), HOST);

	foreach (string command; ["", "sh", "git gc 'alice/tools'", "git-upload-pack 'alice/tools'; id"])
		check(format("run '%s'", command), finish(start(["sh", alice, command])).status == 1, "was accepted");

	string other = git(local, "commit-tree", "-m", "Other", "HEAD^{tree}");
	fails("rewrite the default", "remote: main is protected", alice, "-C", local, "push", "-f", remote,
		other ~ ":main");
	// Git would go on without the hook
	string hook = data ~ "/hooks/update";
	run(["chmod", "-x", hook]);
	fails("push without the hook", "which protects branches", alice, "-C", local, "push", remote, "HEAD:free");
	run(["chmod", "+x", hook]);

	// Hooks of the repository, which is not trusted
	string hooks = data ~ "/repos/alice/tools/hooks";
	mkdirRecurse(hooks);
	write(hooks ~ "/pre-receive", "#!/bin/sh\ntouch '" ~ work ~ "/hooked'\n");
	run(["chmod", "+x", hooks ~ "/pre-receive"]);
	commit(local, "Second change");
	ok("push again", finish(startGit(alice, "-C", local, "push", "-q", remote, "HEAD:main")));
	check("no hook", exists(work ~ "/hooked") == false, "it ran");

	// Pull requests follow
	commit(local, "Feature");
	Ended feature = finish(startGit(alice, "-C", local, "push", "-q", remote, "HEAD:feature"));
	ok("push feature", feature);
	has("link", feature.output, "remote:   " ~ WEB ~ "/repos/alice/tools/pulls/new?from=feature");
	string opened = status("alice", "-d", "from=feature&into=alice/tools:main&title=Feature", tools ~ "/pulls/new");
	has("open pull request", opened, "/pulls/1");
	commit(local, "Later change");
	ok("push more", finish(startGit(alice, "-C", local, "push", "-q", remote, "HEAD:feature")));
	check("pull request follows", eventually(() => page("alice", tools ~ "/pulls/1").canFind("Later change")),
		"it did not");

	// Too big
	import std.random : Random, uniform;
	Random random = Random(1);
	ubyte[] big = new ubyte[](2 * 1024 * 1024);
	foreach (ref ubyte b; big)
		b = uniform!ubyte(random);
	run(["git", "-C", local, "checkout", "-q", "-b", "big"]);
	write(local ~ "/big", big);
	git(local, "add", ".");
	commit(local, "Big");
	fails("push too much", "maximum allowed size", alice, "-C", local, "push", remote, "HEAD:big");
	git(local, "checkout", "-q", "master");

	// Holds the repository until git is done
	string repository = data ~ "/repos/alice/tools";
	git(repository, "config", "core.filesRefLockTimeout", "20000");
	commit(local, "Slow change");
	string lock = repository ~ "/refs/heads/slow.lock";
	write(lock, "");
	Program push = startGit(alice, "-C", local, "push", "-q", remote, "HEAD:slow");
	string tip = git(local, "rev-parse", "HEAD");
	eventually(() => finish(start(["git", "-C", repository, "cat-file", "-e", tip])).status == 0);
	same("delete while pushing", status("alice", "-d", "confirm=on", tools ~ "/settings/delete"), "409");
	same("protect while pushing", status("alice", "-d", "branch=feature", tools ~ "/settings/branches/protect"),
		"409");
	remove(lock);
	ok("slow push", finish(push));
	string answer;
	eventually(()
	{
		answer = status("alice", "-d", "name=renamed", tools ~ "/settings/rename");
		return answer != "409";
	});
	same("rename after pushing", answer, format("303 %s/repos/alice/renamed/settings?saved=1", url));

	status("root", "-d", "x=y", url ~ "/users/alice");
	same("key of inactive", lookUp(aliceKey), "");
	fails("fetch as inactive", "key was removed", alice, "ls-remote", HOST ~ "/alice/renamed");

	version (linux)
		refused("second server", "Another server", binary, "--port", "0", "--data", data, "--ssh-url", HOST);
}
