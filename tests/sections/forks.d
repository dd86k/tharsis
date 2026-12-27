/// Forking repositories.
module sections.forks;

import std.algorithm.searching : count;
import std.file : dirEntries, DirEntry, exists, mkdirRecurse, readText, SpanMode, write;
import std.format : format;
import std.stdio : File;
import harness;

/// Address of the repositories.
private string repos;

///
void testForks()
{
	serveForge();
	repos = url ~ "/repos";
	string local = makeLocal();
	create("alice", "tools", "public=on&description=My+%3Ctools%3E");
	string origin = data ~ "/repos/alice/tools";
	string dropped = git(local, "rev-parse", "HEAD");
	ok("push", "git", "-C", local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main", "HEAD:topic", "HEAD:v1");
	run(["git", "-C", local, "commit", "-q", "--amend", "-m", "Rewritten change"]);
	git(local, "tag", "-a", "-m", "Release", "v2");
	status("alice", "-d", "branch=main", repos ~ "/alice/tools/settings/branches/unprotect");
	ok("push again", "git", "-C", local, "push", "-qf", remote("alice", "alice/tools"),
		"HEAD:main", "HEAD:topic", ":v1", "v2");
	git(origin, "update-ref", "refs/notes/hidden", "main");

	checkForm();
	checkCopy(local, dropped);
	checkPrivate();
	checkOrigin(local);

	string[] answers;
	Program[] race;
	foreach (size_t i; 0 .. 8)
		race ~= startStatus("Bob", "-d", "name=race", repos ~ "/alice/again/fork");
	foreach (Program program; race)
		answers ~= statusOf(finish(program))[0 .. 3];
	same("same name at once", format("%d forked, %d refused", answers.count("303"), answers.count("400")),
		"1 forked, 7 refused");

	checkBroken();
	version (Posix)
		checkSlow();
}

/// Check who gets the form, and what it accepts.
private void checkForm()
{
	string form = repos ~ "/alice/tools/fork";
	same("form as visitor", status(VISITOR, form), format("303 %s/login?next=/repos/alice/tools/fork", url));
	same("as visitor", status(VISITOR, "-d", "name=x", form), format("303 %s/login?next=/repos", url));
	same("from elsewhere", status("Bob", "-H", "Origin: http://evil", "-d", "name=x", form), "403");
	string content = page("Bob", form);
	has("form name", content, `name="name" value="tools"`);
	has("form description", content, `value="My &lt;tools&gt;"`);
	has("form public", content, `name="public" checked`);
	has("link to the form", page("Bob", repos ~ "/alice/tools"), `href="/repos/alice/tools/fork"`);
	lacks("link as visitor", page(VISITOR, repos ~ "/alice/tools"), "/fork");
	foreach (string name; ["", ".git", "../x", "a/b", "a b", "a.", "a\nb"])
		same(format("name '%s'", name), status("Bob", "--data-urlencode", "name=" ~ name, form), "400");
	same("bad description", status("Bob", "-d", "name=x&description=a%0Ab", form), "400");
	content = page("alice", "-d", "name=tools&description=%3Cb%3E", form);
	has("over itself", content, "You already have something of this name");
	has("filled again", content, `value="&lt;b&gt;"`);
	check("nothing created", exists(data ~ "/repos/Bob") == false, "there is something");
}

/// Check that a fork has everything it should, and nothing else.
private void checkCopy(string local, string dropped)
{
	string fork = data ~ "/repos/Bob/tools";
	same("fork", status("Bob", "-d", "name=tools&public=on&description=Mine", repos ~ "/alice/tools/fork"),
		format("303 %s/Bob/tools", repos));
	string content = page(VISITOR, repos ~ "/Bob/tools");
	has("content", content, "Rewritten change");
	has("description", content, "Mine");
	has("branch", content, "<dt>Default branch:</dt><dd>main</dd>");
	has("refs", content, "<dt>Branches:</dt><dd>2</dd><dt>Tags:</dt><dd>1</dd>");
	has("link to the original", content, `<dt>Fork of:</dt><dd><a href="/repos/alice/tools">alice/tools</a>`);
	has("link to the forks", page(VISITOR, repos ~ "/alice/tools"),
		`<dt>Forks:</dt><dd><a href="/repos/alice/tools/forks">1</a>`);
	has("list of forks", page(VISITOR, repos ~ "/alice/tools/forks"), `href="/repos/Bob/tools"`);
	lacks("no forks", page(VISITOR, repos ~ "/Bob/tools"), "Forks:");
	same("refs on disk", git(fork, "for-each-ref", "--format=%(refname)"),
		"refs/heads/main\nrefs/heads/topic\nrefs/tags/v2");
	refused("rewritten commit", "Not a valid object", "git", "-C", fork, "cat-file", "-p", dropped);
	ok("whole", "git", "-C", fork, "fsck", "--strict");
	check("no alternates", exists(fork ~ "/objects/info/alternates") == false, "there are");
	lacks("configuration", readText(fork ~ "/config"), "remote");
	same("nothing unfinished", list(data ~ "/repos/.unfinished/Bob"), "");

	commit(local, "Only in the fork");
	ok("push to the fork", "git", "-C", local, "push", "-q", remote("Bob", "Bob/tools"), "HEAD:main");
	refused("push of the original's owner", "not push",
		"git", "-C", local, "push", remote("alice", "Bob/tools"), "HEAD:main");
	has("fork changed", page(VISITOR, repos ~ "/Bob/tools"), "Only in the fork");
	lacks("original did not", page(VISITOR, repos ~ "/alice/tools"), "Only in the fork");
	same("fork again", status("Bob", "-d", "name=tools", repos ~ "/alice/tools/fork"), "400");
	same("own one", status("alice", "-d", "name=mine", repos ~ "/alice/tools/fork"),
		format("303 %s/alice/mine", repos));
}

/// Check that private repositories stay so.
private void checkPrivate()
{
	string secret = repos ~ "/alice/secret";
	create("alice", "secret");
	status("alice", "-d", "name=carol&access=read", secret ~ "/settings");
	has("form", page("carol", secret ~ "/fork"), "Starts private");
	same("fork an empty one", status("carol", "-d", "name=secret&public=on", secret ~ "/fork"),
		format("303 %s/carol/secret", repos));
	same("as its owner", status("carol", repos ~ "/carol/secret"), "200");
	same("as visitor", status(VISITOR, repos ~ "/carol/secret")[0 .. 3], "303");
	same("as owner of the original", status("alice", repos ~ "/carol/secret"), "404");
	lacks("hidden fork", page("alice", secret), "Forks:");
	lacks("hidden fork", page("alice", secret ~ "/forks"), "carol/secret");
	has("link to the original", page("carol", repos ~ "/carol/secret"), "Fork of:");
	status("carol", "-d", "public=on", repos ~ "/carol/secret/settings");
	lacks("hidden original", page(VISITOR, repos ~ "/carol/secret"), "alice/secret");
	has("fork made public", page("alice", secret), "Forks:");
}

/// Check what happens to a fork along with its original.
private void checkOrigin(string local)
{
	string fork = repos ~ "/Bob/tools";
	status("alice", "-d", "name=renamed", repos ~ "/alice/tools/settings/rename");
	has("original renamed", page(VISITOR, fork), `<a href="/repos/alice/renamed">`);
	status("Bob", "-d", "name=moved", fork ~ "/settings/rename");
	fork = repos ~ "/Bob/moved";
	has("fork renamed", page(VISITOR, repos ~ "/alice/renamed/forks"), "Bob/moved");
	status("alice", "-d", "confirm=on", repos ~ "/alice/renamed/settings/delete");
	foreach (DirEntry entry; dirEntries(data ~ "/repos/.trash", SpanMode.shallow))
		removeFolder(entry.name);
	lacks("original deleted", page(VISITOR, fork), "Fork of:");
	ok("still whole", "git", "clone", "-q", fork, work ~ "/clone");
	create("alice", "renamed", "public=on");
	lacks("name used again", page(VISITOR, fork), "Fork of:");
	create("alice", "again", "public=on");
	ok("push for later", "git", "-C", local, "push", "-q", remote("alice", "alice/again"), "HEAD:main");
}

/// Check that a failed copy leaves nothing.
private void checkBroken()
{
	create("alice", "broken", "public=on");
	string head = data ~ "/repos/alice/broken/refs/heads/main";
	mkdirRecurse(data ~ "/repos/alice/broken/refs/heads");
	write(head, "0123456789012345678901234567890123456789\n");
	string form = repos ~ "/alice/broken/fork";
	string fork = repos ~ "/Bob/broken";
	same("broken", status("Bob", "-d", "name=broken", form), "303 " ~ fork);
	string content = page("Bob", "-w", "%{http_code}", fork);
	has("failed", content, "could not be copied");
	has("failed", content, "</html>");
	same("told once", status("Bob", fork), "404");
	check("name is free", exists(data ~ "/repos/Bob/broken") == false, "it is taken");
	lacks("no fork", page("alice", repos ~ "/alice/broken/forks"), "Bob/broken");
}

/// Check copies that take long. Git waits on reading a named pipe.
version (Posix) private void checkSlow()
{
	string config = data ~ "/repos/alice/again/config";
	string normal = readText(config);
	string pipe = work ~ "/pipe";
	run(["mkfifo", pipe]);
	string form = repos ~ "/alice/again/fork";

	// Start forks that wait
	void startSlow(string[] names...)
	{
		write(config, format("%s[include]\n\tpath = %s\n", normal, pipe));
		Program[] forks;
		foreach (string name; names)
			forks ~= startStatus("Bob", "-d", "name=" ~ name, form);
		foreach (size_t i, Program fork; forks)
			same("slow " ~ names[i], statusOf(finish(fork)), format("303 %s/Bob/%s", repos, names[i]));
	}

	// Let them go on
	void resume()
	{
		write(config, normal);
		// For writing only, this would wait if nobody reads
		File(pipe, "r+").close();
	}

	startSlow("one", "two", "three", "four");
	string slow = repos ~ "/Bob/one";
	string content = page("Bob", "-i", slow);
	has("still copying", content, "HTTP/1.1 503");
	has("still copying", content, "Refresh: 2");
	has("still copying", content, "Copying Bob/one");
	same("as another user", status("alice", slow), "404");
	same("as visitor", status(VISITOR, slow)[0 .. 3], "303");
	refused("clone", "503", "git", "clone", remote("Bob", "Bob/one"), work ~ "/early");
	lacks("in no list", page("Bob", repos ~ "/Bob"), "Bob/one");
	has("too many", page("carol", "-d", "name=five", form), "Too many repositories");
	check("name of the fifth is free", exists(data ~ "/repos/carol/five") == false, "it is taken");
	same("create under its name", status("Bob", "-d", "name=one&branch=main", url ~ "/new"), "400");
	same("rename to its name", status("Bob", "-d", "name=one", repos ~ "/Bob/moved/settings/rename"), "400");
	same("delete user", status("root", "-d", "confirm=on", url ~ "/users/Bob/delete"), "400");
	resume();
	foreach (string name; ["one", "two", "three", "four"])
		check(name ~ " done", eventually(() => status("Bob", repos ~ "/Bob/" ~ name) == "200"), "it is not");
	has("copied slowly", page("Bob", slow), "Only in the fork");
	same("fork after", status("carol", "-d", "name=five", form), format("303 %s/carol/five", repos));

	startSlow("cut");
	stopAll();
	serve("--data", data);
	repos = url ~ "/repos";
	resume();
	same("cut short", status("Bob", repos ~ "/Bob/cut"), "404");
	same("name is free after a restart", status("Bob", "-d", "name=cut", repos ~ "/alice/again/fork"),
		format("303 %s/Bob/cut", repos));
}
