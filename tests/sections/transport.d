/// Cloning and pushing in all ways git does, and limits.
module sections.transport;

import std.algorithm.searching : canFind, count;
import std.array : array, split;
import std.file : dirEntries, DirEntry, read, rename, SpanMode, write;
import std.format : format;
import std.range : repeat;
import std.string : lineSplitter, toLower;
import harness;

/// Address of the repository.
private string tools;
/// Address of the repository for git.
private string origin;

///
void testTransport()
{
	serveForge();
	createTools();
	string local = makeLocal();
	checkGit(local);
	string bomb = work ~ "/bomb.gz";
	write(bomb, gzip(new ubyte[11 << 20]));
	checkCompression(local, bomb);
	checkForms();
	checkUploads(local);

	rename(data, work ~ "/data.before");
	serveForge("--max-push", "1");
	createTools();
	checkLimit(local, bomb);
}

/// Create the repository.
private void createTools()
{
	create("alice", "tools");
	tools = url ~ "/repos/alice/tools";
	origin = remote("alice", "alice/tools");
}

/// Check all that git does.
private void checkGit(string local)
{
	string clone = work ~ "/clone";
	ok("push", "git", "-C", local, "push", "-q", origin, "HEAD:main");
	ok("clone", "git", "clone", "-q", origin, clone);
	commit(local, "Second change");
	git(local, "tag", "v1");
	git(local, "tag", "-a", "-m", "Second release", "v2");
	ok("push tags", "git", "-C", local, "push", "-q", origin, "HEAD:main", "v1", "v2");
	ok("fetch", "git", "-C", clone, "pull", "-q", "--tags");
	same("fetched", git(clone, "log", "-1", "--format=%s"), "Second change");
	same("fetched tags", git(clone, "tag"), "v1\nv2");
	ok("clone using the first protocol",
		"git", "-c", "protocol.version=0", "clone", "-q", origin, work ~ "/first");
	same("same clone", git(work ~ "/first", "rev-parse", "HEAD"), git(local, "rev-parse", "HEAD"));
	ok("shallow clone", "git", "clone", "-q", "--depth", "1", origin, work ~ "/shallow");
	same("shallow", git(work ~ "/shallow", "rev-list", "--count", "HEAD"), "1");
	git(local, "commit", "-q", "--amend", "--allow-empty", "-m", "Changed again");
	refused("push over changes", "non-fast-forward", "git", "-C", local, "push", origin, "HEAD:main");
	status("alice", "-d", "branch=main", url ~ "/repos/alice/tools/settings/branches/unprotect");
	ok("force push", "git", "-C", local, "push", "-q", "--force", origin, "HEAD:main");
	has("force pushed", page("alice", tools), "Changed again");
	ok("push branch", "git", "-C", local, "push", "-q", origin, "HEAD:topic");
	ok("delete branch", "git", "-C", local, "push", "-q", origin, ":topic");
	lacks("deleted branch", page("alice", tools ~ "/refs"), "topic");

	// Git sends more than 1 MiB in chunks
	write(local ~ "/big", noise(2 << 20));
	git(local, "add", "big");
	commit(local, "Big change");
	ok("big push", "git", "-C", local, "push", "-q", origin, "HEAD:big");
	ok("big clone", "git", "clone", "-q", "-b", "big", origin, work ~ "/big");
	check("same content", read(local ~ "/big") == read(work ~ "/big/big"), "it differs");

	// Git compresses requests from 1 KiB
	string branches;
	foreach (size_t i; 0 .. 40)
		branches ~= format("commit refs/heads/many-%d\ncommitter Tester <tester@localhost> %d +0000\n" ~
			"data 5\nMany\nfrom refs/heads/master^0\n\n", i, 1_700_000_000 + i);
	run(["git", "-C", local, "fast-import", "--quiet"], branches);
	ok("push many branches", "git", "-C", local, "push", "-q", origin, "refs/heads/many-*");
	string trace = work ~ "/trace";
	ok("fetch many branches",
		finish(start(["git", "clone", "-q", origin, work ~ "/many"], null, ["GIT_TRACE_CURL": trace])));
	bool compressed;
	foreach (string line; lineSplitter(cast(string)read(trace)))
		compressed |= line.toLower.canFind("content-encoding: gzip");
	check("git compressed", compressed, "it did not");
	same("fetched branches", format("%d", git(work ~ "/many", "branch", "-r").count("many-")), "40");
}

/// Check compressed requests, one of them being bomb.
private void checkCompression(string local, string bomb)
{
	enum FETCH = "application/x-git-upload-pack-request";
	string request = work ~ "/request";
	string compressed = work ~ "/request.gz";
	string cut = work ~ "/request.cut";
	string want = format("0032want %s\n00000009done\n", git(local, "rev-parse", "HEAD"));
	write(request, want);
	write(compressed, gzip(want));
	write(cut, gzip(want)[0 .. 30]);

	string answer;
	same("plain request", post("upload-pack", FETCH, request, null, answer), "200");
	has("plain answer", answer, "PACK");
	foreach (string name; ["gzip", "x-gzip"])
	{
		same(name ~ " request", post("upload-pack", FETCH, compressed, name, answer), "200");
		has(name ~ " answer", answer, "PACK");
	}
	same("not compressed", post("upload-pack", FETCH, request, "gzip", answer), "400");
	same("cut short", post("upload-pack", FETCH, cut, "gzip", answer), "400");
	same("other compression", post("upload-pack", FETCH, request, "br", answer), "415");
	foreach (string service; ["upload-pack", "receive-pack"])
		same(service ~ " from a form", post(service, "text/plain", request, null, answer), "415");
	same("fetch request growing", post("upload-pack", FETCH, bomb, "gzip", answer), "413");
	same("unknown service", status("alice", tools ~ "/info/refs?service=git-x"), "403");
	same("old protocol", status("alice", tools ~ "/info/refs"), "403");
}

/// Check how much forms can have.
private void checkForms()
{
	// Name of a field with this many bytes in a file
	string field(size_t length)
	{
		string path = format("%s/field-%d", work, length);
		write(path, "name=" ~ 'x'.repeat(length).array);
		return "@" ~ path;
	}
	same("visitor", status(VISITOR, "-d", field(60_000), url ~ "/login"), "403");
	same("too much from a visitor", status(VISITOR, "-d", field(70_000), url ~ "/login"), "413");
	same("account", status("alice", "-d", field(1_000_000), url ~ "/new"), "400");
	same("too much from an account", status("alice", "-d", field(1_100_000), url ~ "/new"), "413");
	same("made up session", status(VISITOR, "-b", "tharsis_session=x", "-d", field(70_000), url ~ "/new"), "413");
}

/// Check that bodies are not kept in memory, and refused before they are sent.
private void checkUploads(string local)
{
	import std.stdio : File;

	enum PUSH = "application/x-git-receive-pack-request";
	string huge = work ~ "/huge";
	File file = File(huge, "wb");
	file.seek((300 << 20) - 1);
	file.rawWrite("\0");
	file.close();

	string upload(string[] options...)
	{
		return page(VISITOR, options ~ ["-H", "Content-Type: " ~ PUSH, "-H", "Expect: 100-continue",
			"--expect100-timeout", "60", "-o", NULL_FILE, "-w", "%{http_code} %{size_upload}",
			"-T", huge, "-X", "POST", tools ~ "/git-receive-pack"]);
	}
	same("push as a visitor", upload(), "401 0");
	same("push with a wrong password", upload("-u", "alice:wrong"), "401 0");
	same("push without permission", upload("-u", "carol:password1"), "404 0");
	version (linux)
	{
		size_t before = serverMemory();
		same("huge push", upload("-u", "alice:password1"), format("200 %d", 300 << 20));
		size_t more = serverMemory() - before;
		check("memory of a huge push", more < 50, format("%d MiB more", more));
		same("uploads left open", format("%d", serverUploads()), "0");

		Program push = start(curl(VISITOR) ~ ["-u", "alice:password1", "-H", "Content-Type: " ~ PUSH,
			"--limit-rate", "100k", "-o", NULL_FILE, "-T", huge, "-X", "POST", tools ~ "/git-receive-pack"]);
		check("slow push", eventually(() => serverUploads() == 1), "it never started");
		stop(push);
		check("lost push", eventually(() => serverUploads() == 0), "it is still open");
	}
	foreach (DirEntry entry; dirEntries(data ~ "/repos", SpanMode.shallow))
		check("no files left", entry.name.canFind(".upload-") == false, entry.name);

	// Who can read is asked again once all of it is there
	string body_ = format("0032want %s\n00000009done\n", git(local, "rev-parse", "HEAD"));
	string answer = sendSlowly(body_, () {});
	has("slow fetch", answer, "HTTP/1.1 401");
	status("alice", "-d", "public=on", tools ~ "/settings");
	answer = sendSlowly(body_, () {});
	has("slow fetch when public", answer, "HTTP/1.1 200");
	answer = sendSlowly(body_, () { status("alice", "-d", "x=y", tools ~ "/settings"); });
	has("private meanwhile", answer, "HTTP/1.1 401");
}

/// Fetch as a visitor with a pause in the middle of the body to do something. The answer.
private string sendSlowly(string body_, void delegate() pause)
{
	import core.thread : Thread;
	import core.time : msecs;
	import std.conv : to;
	import std.socket : InternetAddress, TcpSocket;

	TcpSocket socket = new TcpSocket(new InternetAddress("127.0.0.1", url.split(":")[$ - 1].to!ushort));
	scope(exit) socket.close();
	socket.send(format("POST %s/git-upload-pack HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n" ~
		"Content-Type: application/x-git-upload-pack-request\r\nContent-Length: %d\r\n\r\n%s",
		tools[url.length .. $], body_.length, body_[0 .. 10]));
	Thread.sleep(200.msecs);
	pause();
	socket.send(body_[10 .. $]);
	string answer;
	char[4096] buffer;
	for (ptrdiff_t count = socket.receive(buffer); count > 0; count = socket.receive(buffer))
		answer ~= buffer[0 .. count];
	return answer;
}

/// Check --max-push 1.
private void checkLimit(string local, string bomb)
{
	ok("small push", "git", "-C", local, "push", "-q", origin, "HEAD~1:refs/heads/main");
	refused("push past the limit", "413", "git", "-C", local, "push", origin, "HEAD:big");
	// The server itself stops reading past 10 MiB
	write(local ~ "/big", noise(11 << 20));
	git(local, "commit", "-q", "-a", "-m", "Bigger change");
	refused("push far past the limit", "", "git", "-C", local, "push", origin, "HEAD:big");
	string answer;
	same("push request growing",
		post("receive-pack", "application/x-git-receive-pack-request", bomb, "gzip", answer), "413");
	lacks("nothing arrived", page("alice", tools ~ "/refs"), ">big</a>");
	ok("small push after", "git", "-C", local, "push", "-q", origin, "HEAD~2:refs/heads/after");
}

/// Post a file to a service of git as alice, compressed as encoding if any. Its
/// status, setting answer to the content.
private string post(string service, string type, string file, string encoding, out string answer)
{
	string path = work ~ "/answer";
	write(path, "");
	string[] options = ["-u", "alice:password1", "-o", path, "-w", "%{http_code}", "-H", "Content-Type: " ~ type];
	if (encoding)
		options ~= ["-H", "Content-Encoding: " ~ encoding];
	string code = page(VISITOR, options ~ ["--data-binary", "@" ~ file, format("%s/git-%s", tools, service)]);
	answer = cast(string)read(path);
	return code;
}

/// Compress content as gzip.
private const(ubyte)[] gzip(const(void)[] content)
{
	import std.zlib : Compress, HeaderFormat;
	Compress compressor = new Compress(HeaderFormat.gzip);
	const(void)[] compressed = compressor.compress(content);
	compressed ~= compressor.flush();
	return cast(const(ubyte)[])compressed;
}

/// Bytes that git cannot compress.
private ubyte[] noise(size_t length)
{
	import std.random : Mt19937, unpredictableSeed;
	Mt19937 random = Mt19937(unpredictableSeed);
	uint[] numbers = new uint[length / uint.sizeof];
	foreach (ref uint number; numbers)
	{
		number = random.front;
		random.popFront();
	}
	return cast(ubyte[])numbers;
}
