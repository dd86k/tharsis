/// Access tokens, for Git over HTTP and feed readers.
module sections.tokens;

import std.algorithm.searching : canFind;
import std.array : replicate;
import std.file : read, readText, write;
import std.format : format;
import std.string : split;
import harness;

/// Address of the own account.
private string account;

///
void testTokens()
{
	serveForge();
	account = url ~ "/account";
	create("alice", "tools");
	create("Bob", "public", "public=on");
	checkForm();
	checkGit();
	checkHelper();
	checkElsewhere();
}

/// Create a token as user from the fields of a form. The token.
private string createToken(string user, string fields)
{
	string[] found = page(user, "-d", fields, account ~ "/tokens").between(`<code class="copy">`, "</code>");
	check("create token", found.length == 1, "it was not shown");
	return found.length ? found[0] : null;
}

/// Address to remove the last token of a user.
private string lastRemoval(string user)
{
	string id = page(user, account).between("/account/tokens/", "/delete")[$ - 1];
	return format("%s/tokens/%s/delete", account, id);
}

/// Check creating and removing them.
private void checkForm()
{
	string tokens = account ~ "/tokens";
	enum FIELDS = "name=CI&life=month";
	same("create as visitor", status(VISITOR, "-d", FIELDS, tokens), format("303 %s/login?next=/repos", url));
	same("create from elsewhere", status("carol", "-H", "Origin: http://evil", "-d", FIELDS, tokens), "403");
	foreach (string bad; ["life=month", "name=+&life=month", "name=a%0Ab&life=month", "name=a", "name=a&life=x"])
		same(format("create by '%s'", bad), status("carol", "-d", bad, tokens), "400");
	has("keeps what was entered", page("carol", "-d", "name=a%0Ab&life=year&push=on", tokens),
		`<option value="year" selected>`);
	lacks("none yet", page("carol", account), "/account/tokens/");

	string answer = page("carol", "-i", "-d", "name=%3Cb%3E&life=month", tokens);
	has("not kept by browsers", answer, "Cache-Control: no-store");
	string token = answer.between(`<code class="copy">`, "</code>")[0];
	has("recognizable", token, "tharsis_");
	string content = page("carol", account);
	has("listed", content, "&lt;b&gt;<br>");
	has("reads", content, `<span class="muted">Read</span>`);
	has("not used", content, `<td class="nowrap">Never</td>`);
	lacks("shown once", content, token);
	lacks("tokens of others", page("Bob", account), "/account/tokens/");
	lacks("not in the log", serverLog(), token);
	check("not in the database", (cast(string)read(data ~ "/accounts.db")).canFind(token) == false, "it is");

	string removal = lastRemoval("carol");
	same("remove that of another", status("Bob", "-d", "", removal), "404");
	same("remove nonsense", status("carol", "-d", "", tokens ~ "/x/delete"), "404");
	same("remove from elsewhere", status("carol", "-H", "Origin: http://evil", "-d", "", removal), "403");
	same("remove", status("carol", "-d", "", removal), format("303 %s#tokens", account));
	same("remove again", status("carol", "-d", "", removal), "404");
}

/// Check cloning and pushing.
private void checkGit()
{
	string local = makeLocal();
	string pusher = createToken("alice", "name=Push&life=forever&push=on");
	string reader = createToken("alice", "name=Read&life=quarter");
	string bob = createToken("Bob", "name=Push&life=year&push=on");
	ok("push", "git", "-C", local, "push", "-q", remote("alice", "alice/tools", pusher), "HEAD:main");
	ok("clone", "git", "clone", "-q", remote("alice", "alice/tools", reader), work ~ "/clone");
	same("cloned", readText(work ~ "/clone/file"), "hello\n");
	ok("name in other case", "git", "ls-remote", remote("ALICE", "alice/tools", reader));
	refused("push by reading", "This access token can only read",
		"git", "-C", local, "push", remote("alice", "alice/tools", reader), "HEAD:other");
	// Tells first what no token would change
	refused("push to that of another", "but not push to it",
		"git", "-C", local, "push", remote("alice", "Bob/public", pusher), "HEAD:main");
	refused("clone that of another", "not found", "git", "ls-remote", remote("Bob", "alice/tools", bob));
	refused("name of another", "Authentication failed", "git", "ls-remote", remote("alice", "alice/tools", bob));
	// Git only sends a token when asked to log in, and public repositories do not
	string advertised = url ~ "/repos/Bob/public/info/refs?service=git-upload-pack";
	same("public by a wrong one", status(VISITOR, "-u", "Bob:tharsis_" ~ "0".replicate(40), advertised), "401");
	// Sent directly, as git asks before it pushes
	same("skip asking", status(VISITOR, "-u", "alice:" ~ reader,
		"-H", "Content-Type: application/x-git-receive-pack-request", "-d", "0000",
		url ~ "/repos/alice/tools/git-receive-pack"), "403");
	lacks("used", page("alice", account), `<td class="nowrap">Never</td><td class="nowrap">Never</td>`);

	status("alice", "-d", "current=password1&password=password2&again=password2", account, "-c",
		work ~ "/alice.cookies");
	ok("after changing the password", "git", "ls-remote", remote("alice", "alice/tools", reader));
	status("root", "-d", "x=y", url ~ "/users/Bob");
	same("inactive account", status(VISITOR, "-u", "Bob:" ~ bob, advertised), "401");
	status("root", "-d", "active=on", url ~ "/users/Bob");
	same("active again", status(VISITOR, "-u", "Bob:" ~ bob, advertised), "200");
}

/// Check a credential helper, which forgets a token once it is removed.
private void checkHelper()
{
	string file = work ~ "/credentials";
	string token = createToken("alice", "name=Helper&life=month");
	write(file, format("%s\n", url.split("://")[0] ~ "://alice:" ~ token ~ "@" ~ url.split("://")[1]));
	string[] command = ["git", "-c", format("credential.helper=store --file='%s'", file),
		"ls-remote", url ~ "/repos/alice/tools"];
	ok("helper", command);
	has("helper keeps it", readText(file), token);
	status("alice", "-d", "", lastRemoval("alice"));
	refused("helper with a removed token", "Authentication failed", command);
	lacks("helper forgets it", readText(file), token);
}

/// Check what else takes tokens, and what does not.
private void checkElsewhere()
{
	string token = createToken("alice", "name=Reader&life=month");
	string feed = url ~ "/repos/alice/tools/changelog.atom";
	same("feed", status(VISITOR, "-u", "alice:" ~ token, feed), "200");
	same("feed by the name of another", status(VISITOR, "-u", "Bob:" ~ token, feed), "401");
	same("log in to the pages", login("alice", token, "second"), "403");
	same("pages", status(VISITOR, "-u", "alice:" ~ token, url ~ "/repos/alice/tools")[0 .. 3], "303");

	// Guessing the password of someone must not stop their scripts
	foreach (size_t i; 0 .. 10)
		login("alice", "wrong", "second");
	same("password has to wait", status(VISITOR, "-u", "alice:password3", feed), "429");
	same("token does not", status(VISITOR, "-u", "alice:" ~ token, feed), "200");
}
