/// Limits for visitors without an account.
module sections.limits;

import core.thread : Thread;
import core.time : msecs;
import std.algorithm.searching : canFind, count;
import std.array : replicate;
import std.file : mkdir, write;
import std.format : format;
import harness;

/// Address of the repositories.
private string repos;

///
void testLimits()
{
	serveForge("--visitor-header", "X-Real-IP", "--visitor-rate", "6");
	repos = url ~ "/repos";
	create("alice", "tools", "public=on");
	create("alice", "secret");
	string local = makeLocal();
	git(local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main");
	checkPages();
	checkAddresses();
	checkGit();
	checkClones(local);
	checkWaiting();
	checkOff(local);
}

/// Options of curl to be a visitor from an address.
private string[] from(string address)
{
	return ["-H", "X-Real-IP: " ~ address];
}

/// Statuses of asking for the repositories some times from an address.
private string visit(string address, size_t times)
{
	string statuses;
	foreach (size_t i; 0 .. times)
		statuses ~= status(VISITOR, from(address) ~ repos) ~ " ";
	return statuses;
}

/// Check what is limited, and what is said about it.
private void checkPages()
{
	string tools = repos ~ "/alice/tools";
	foreach (string path; ["", "/files", "/changelog", "/pulls", "/refs", "/compare"])
		same("page" ~ path, status(VISITOR, from("192.0.2.1") ~ (tools ~ path)), "200");
	foreach (string path; ["", "/files", "/pulls", "/pulls/1", "/raw?path=file"])
		same("too many" ~ path, status(VISITOR, from("192.0.2.1") ~ (tools ~ path)), "429");
	string content = page(VISITOR, from("192.0.2.1") ~ ["-i", repos]);
	has("title", content, "<h1>429 Too many requests</h1>");
	has("why", content, "Visitors can make 6 requests a minute, and this address used that up. Try again in ");
	has("way out", content, "There is no such limit when logged in.");
	check("when to come back", between(content, "Retry-After: ", "\r\n").length == 1, "not told");
	same("logged once", format("%d", serverLog().count("Limiting visitors from 192.0.2.1")), "1");

	foreach (string path; ["/", "/style.css", "/robots.txt", "/login"])
		same("free " ~ path, status(VISITOR, from("192.0.2.1") ~ (url ~ path)), "200");
	same("log in", status(VISITOR, from("192.0.2.1") ~ ["-d", "name=alice&password=password1", url ~ "/login"]),
		format("303 %s/", url));
	foreach (size_t i; 0 .. 8)
		same("logged in", status("alice", from("192.0.2.1") ~ tools), "200");
	same("made up session", status(VISITOR, from("192.0.2.1") ~ ["-b", "tharsis_session=x", tools]), "429");
	same("login meant for git", status(VISITOR, from("192.0.2.1") ~ ["-u", "alice:password1", tools]), "429");
}

/// Check who counts as the same visitor.
private void checkAddresses()
{
	string all = "200 ".replicate(6);
	same("someone else", visit("192.0.2.2", 7), all ~ "429 ");
	same("made up address before", visit("192.0.2.3, 192.0.2.2", 1), "429 ");
	same("same by IPv6", visit("::ffff:192.0.2.2", 1), "429 ");
	same("IPv6", visit("2001:db8:1:2::1", 6), all);
	same("same home", visit("2001:db8:1:2:ffff::2", 1), "429 ");
	same("other home", visit("2001:db8:1:3::1", 1), "200 ");
	lacks("nothing odd yet", serverLog(), "without an address");
	same("no address", visit("nonsense", 6), all);
	same("no header", status(VISITOR, repos), "429");
	same("told once", format("%d", serverLog().count("without an address in the X-Real-IP header")), "1");
}

/// Check cloning by a visitor who used everything up.
private void checkGit()
{
	string[] clone(string address, string from, string name)
	{
		return ["git", "-c", "http.extraHeader=X-Real-IP: " ~ address, "clone", "-q", from, work ~ "/" ~ name];
	}
	string tools = repos ~ "/alice/tools";
	string service = "/info/refs?service=git-upload-pack";
	ok("clone", clone("192.0.2.4", tools, "free"));
	visit("192.0.2.4", 6);
	refused("clone too often", "requests a minute, and this address used that up", clone("192.0.2.4", tools, "over"));
	same("fetch too often", status(VISITOR, from("192.0.2.4") ~ ["-H",
		"Content-Type: application/x-git-upload-pack-request", "-d", "0000", tools ~ "/git-upload-pack"]), "429");
	foreach (size_t i; 0 .. 8)
		same("with an account", status(VISITOR, from("192.0.2.4") ~ ["-u", "Bob:password1", tools ~ service]), "200");
	// Git only sends its login once asked to
	ok("clone private", clone("192.0.2.4", remote("alice", "alice/secret"), "secret"));
	ok("push", "git", "-c", "http.extraHeader=X-Real-IP: 192.0.2.4", "-C", work ~ "/local", "push", "-q",
		remote("alice", "alice/tools"), "HEAD:refs/heads/more");
}

/// Check that a visitor cannot take all clones the server does at once.
private void checkClones(string local)
{
	import std.random : Random, uniform;

	// Enough that it does not fit between the server and a slow client
	Random random = Random(1);
	uint[] noise = new uint[](8 << 20);
	foreach (ref uint number; noise)
		number = random.uniform!uint;
	write(local ~ "/noise", noise);
	git(local, "add", "noise");
	commit(local, "Noise");
	create("alice", "big", "public=on");
	git(local, "push", "-q", remote("alice", "alice/big"), "HEAD:main");
	restart("--visitor-header", "X-Real-IP");
	string big = repos ~ "/alice/big";
	string wanted = work ~ "/wanted";
	write(wanted, format("0032want %s\n00000009done\n", git(local, "rev-parse", "HEAD")));
	string[] fetch = ["-H", "Content-Type: application/x-git-upload-pack-request", "--data-binary", "@" ~ wanted,
		big ~ "/git-upload-pack"];

	Program[] slow;
	foreach (size_t i; 0 .. 8)
		slow ~= start(curl(VISITOR) ~ from("192.0.2.5") ~ ["--limit-rate", "1k", "-o", NULL_FILE] ~ fetch);
	string service = big ~ "/info/refs?service=git-upload-pack";
	check("ninth clone", eventually(() => status(VISITOR, from("192.0.2.5") ~ service) == "429"), "it can start");
	has("why", page(VISITOR, from("192.0.2.5") ~ service),
		"Visitors can run 8 clones at once, and this address already does. Try again when one is done.");
	same("ninth pack", status(VISITOR, from("192.0.2.5") ~ fetch), "429");
	same("pages", status(VISITOR, from("192.0.2.5") ~ big), "200");
	same("someone else", status(VISITOR, from("192.0.2.6") ~ fetch), "200");
	same("with an account", status(VISITOR, from("192.0.2.5") ~ ["-u", "Bob:password1"] ~ fetch), "200");
	foreach (Program program; slow)
		stop(program);
	check("after they ended", eventually(() => status(VISITOR, from("192.0.2.5") ~ fetch) == "200"), "still refused");

	// Those that fail have to end too
	foreach (size_t i; 0 .. 9)
		same("bad request", status(VISITOR, from("192.0.2.7") ~ ["-H", "Content-Encoding: gzip"] ~ fetch), "400");
	foreach (size_t i; 0 .. 9)
		same("too big", status(VISITOR, from("192.0.2.7") ~ ["-H", "Content-Length: 99999999"] ~ fetch), "413");
	same("after bad requests", status(VISITOR, from("192.0.2.7") ~ fetch), "200");
}

/// Check that there is more to use after a while.
private void checkWaiting()
{
	restart("--visitor-header", "X-Real-IP", "--visitor-rate", "60");
	check("used up", eventually(() => visit("192.0.2.8", 10).canFind("429")), "never");
	Thread.sleep(1100.msecs);
	same("a second later", visit("192.0.2.8", 1), "200 ");
}

/// Check that nobody is limited unless asked for, and folders that are only browsed.
private void checkOff(string local)
{
	restart();
	string statuses;
	foreach (size_t i; 0 .. 130)
		statuses ~= status(VISITOR, "-H", "X-Forwarded-For: 192.0.2.1", url ~ "/repos/none") ~ " ";
	check("no limits", statuses.canFind("429") == false, "there are");
	same("told once", format("%d", serverLog().count("no limits without --visitor-header")), "1");

	stopAll();
	serve("--browse", work, "--visitor-header", "X-Forwarded-For", "--visitor-rate", "3");
	string address = "X-Forwarded-For: 192.0.2.1";
	foreach (string expected; ["200", "200", "200", "429"])
		same("browsing", status(VISITOR, "-H", address, url ~ "/repos/local"), expected);
	lacks("nothing to log in to", page(VISITOR, "-H", address, url ~ "/repos/local"), "logged in");
}

/// Start the server again.
private void restart(string[] options...)
{
	stopAll();
	serve(["--data", data] ~ options);
	repos = url ~ "/repos";
}
