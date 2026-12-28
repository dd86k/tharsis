/// Downloads of all files as archives.
module sections.archives;

import std.algorithm.searching : startsWith;
import std.file : exists, mkdir, read, remove, write;
import std.format : format;
import std.string : lineSplitter, representation;
import std.zip : ArchiveMember, ZipArchive;
import harness;

/// Address of the repository.
private string tools;

///
void testArchives()
{
	serveForge("--visitor-header", "X-Real-IP", "--visitor-rate", "1000");
	string local = makeLocal();
	mkdir(local ~ "/src");
	write(local ~ "/src/caf\xc3\xa9.d", "one\n");
	write(local ~ "/signed", "$Format:%H %G?$\n");
	write(local ~ "/notes", "a\nb\n");
	write(local ~ "/.gitattributes", "signed export-subst\nsrc/* filter=evil\nfile filter=worse\nnotes text\n");
	git(local, "add", ".");
	sign(local);
	git(local, "tag", "v1.0");
	git(local, "tag", "-a", "-m", "Second", "x/v2");
	create("alice", "tools", "public=on");
	git(local, "push", "-q", remote("alice", "alice/tools"), "HEAD:main", "v1.0", "x/v2");
	tools = url ~ "/repos/alice/tools";
	checkContents(git(local, "rev-parse", "HEAD"));
	checkNames();
	checkLinks();
	checkRefusals();
	checkConfiguration();
	checkLimits(local);
	checkBroken();
}

/// Commit what was added with something that looks like a signature.
private void sign(string local)
{
	string text = format("tree %s\nparent %s\nauthor A <a@b> 86400 +0000\ncommitter A <a@b> 86400 +0000\n"~
		"gpgsig -----BEGIN PGP SIGNATURE-----\n \n abcd\n -----END PGP SIGNATURE-----\n\nSigned\n",
		git(local, "write-tree"), git(local, "rev-parse", "HEAD"));
	string file = work ~ "/commit";
	write(file, text);
	git(local, "reset", "-q", "--soft", git(local, "hash-object", "-t", "commit", "-w", file));
}

/// Download an archive to a file. Its path.
private string download(string arguments)
{
	string file = work ~ "/archive";
	if (exists(file))
		remove(file);
	same("download " ~ arguments, page(VISITOR, "-o", file, "-w", "%{http_code}", tools ~ "/archive?" ~ arguments),
		"200");
	return file;
}

/// File in the .tar.gz of main.
private string unpacked(string path)
{
	return run(["tar", "-xzOf", download("at=main&format=tar.gz"), "tools-main/" ~ path]);
}

/// Check what archives have in them.
private void checkContents(string commit)
{
	same("file", unpacked("file"), "hello\n");
	same("in a folder", unpacked("src/caf\xc3\xa9.d"), "one\n");
	same("no signature", unpacked("signed"), commit ~ " N\n");
	string listed = run(["tar", "-tzf", download("at=main&format=tar.gz")]);
	foreach (string line; listed.lineSplitter)
		check("inside of a folder", line.startsWith("tools-main/"), line);

	ZipArchive zip = new ZipArchive(read(download("at=main&format=zip")));
	foreach (string[2] file; [["file", "hello\n"], ["src/caf\xc3\xa9.d", "one\n"], ["notes", "a\nb\n"]])
	{
		ArchiveMember *member = "tools-main/" ~ file[0] in zip.directory;
		check("zip has " ~ file[0], member !is null, "missing");
		if (member)
			check("zipped " ~ file[0], zip.expand(*member) == file[1].representation, "differs");
	}
	immutable(void)[] first = read(download("at=v1.0&format=tar.gz")).idup;
	check("same every time", first == read(download("at=v1.0&format=tar.gz")), "differs");
}

/// Check the names of archives, and their headers.
private void checkNames()
{
	foreach (string[2] name; [["at=main&format=zip", "tools-main.zip"], ["format=tar.gz", "tools-main.tar.gz"],
		["at=v1.0&format=tar.gz", "tools-v1.0.tar.gz"], ["at=x/v2&format=zip", "tools-x-v2.zip"]])
		foreach (string option; ["-i", "-I"])
			has("name", page(VISITOR, option, "--output", "-", tools ~ "/archive?" ~ name[0]),
				format("Content-Disposition: attachment; filename=\"%s\"\r\n", name[1]));
	string headers = page(VISITOR, "-I", tools ~ "/archive?format=zip");
	has("zip", headers, "Content-Type: application/zip\r\n");
	has("no guessing", headers, "X-Content-Type-Options: nosniff\r\n");
	has("gzip", page(VISITOR, "-I", tools ~ "/archive?format=tar.gz"), "Content-Type: application/gzip\r\n");
}

/// Check where archives are linked.
private void checkLinks()
{
	string main = `href="/repos/alice/tools/archive?at=main&amp;format=`;
	string content = page(VISITOR, tools ~ "/files");
	foreach (string kind; ["tar.gz", "zip"])
		has("files", content, format(`%s%s">Download .%s</a>`, main, kind, kind));
	lacks("folder", page(VISITOR, tools ~ "/files?path=src"), "/archive?");
	content = page(VISITOR, tools ~ "/refs");
	has("branch", content, main ~ `zip">.zip</a>`);
	has("tag", content, `href="/repos/alice/tools/archive?at=x/v2&amp;format=tar.gz">.tar.gz</a>`);
	status("alice", "-d", "tag=v1.0&title=&notes=", tools ~ "/releases/new");
	has("release", page(VISITOR, tools ~ "/releases/1"),
		`Source code: <a href="/repos/alice/tools/archive?at=v1.0&amp;format=tar.gz">.tar.gz</a>`);
	git(data ~ "/repos/alice/tools", "tag", "-d", "v1.0");
	lacks("release without its tag", page(VISITOR, tools ~ "/releases/1"), "Source code");
}

/// Check what gives no archive.
private void checkRefusals()
{
	foreach (string bad; ["", "format=", "format=tar", "format=--output%3Dx"])
		same("format " ~ bad, status(VISITOR, tools ~ "/archive?" ~ bad), "400");
	foreach (string bad; ["nope", "--output%3Dx", "main:src"])
		same("revision " ~ bad, status(VISITOR, tools ~ "/archive?format=zip&at=" ~ bad), "404");
	create("alice", "secret");
	string secret = url ~ "/repos/alice/secret/archive?at=main&format=zip";
	same("empty", status("alice", secret), "404");
	same("private as user", status("Bob", secret), "404");
	same("private as visitor", status(VISITOR, secret),
		format("303 %s/login?next=/repos/alice/secret/archive%%3Fat%%3Dmain%%26format%%3Dzip", url));
}

/// Check that the configuration of the repository runs nothing, and changes nothing.
private void checkConfiguration()
{
	string repository = data ~ "/repos/alice/tools";
	string[] kinds = ["tar.gz", "zip"];
	immutable(void)[][] before;
	foreach (string kind; kinds)
		before ~= read(download("at=main&format=" ~ kind)).idup;
	string proof = work ~ "/ran";
	string evil = format("touch '%s'; cat", proof);
	// Not a command line, but the path of a program
	string program = work ~ "/evil.sh";
	write(program, "#!/bin/sh\n" ~ evil ~ "\n");
	version (Posix)
	{
		import std.conv : octal;
		import std.file : setAttributes;
		setAttributes(program, octal!755);
	}
	foreach (string[2] setting; [["tar.tar.gz.command", evil], ["tar.umask", "0077"], ["filter.evil.smudge", evil],
		["filter.evil.required", "true"], ["filter.worse.process", evil], ["filter.worse.required", "true"],
		["gpg.program", program], ["gpg.openpgp.program", program], ["core.autocrlf", "true"], ["core.eol", "crlf"]])
		git(repository, "config", setting[0], setting[1]);
	foreach (size_t i, string kind; kinds)
		check("same " ~ kind, read(download("at=main&format=" ~ kind)) == before[i], "differs");
	check("nothing ran", exists(proof) == false, "a program did");
}

/// Check how many archives can be downloaded at once.
private void checkLimits(string local)
{
	import std.random : Random, uniform;

	// Enough that it does not fit between the server and a slow client
	Random random = Random(1);
	uint[] noise = new uint[](4 << 20);
	foreach (ref uint number; noise)
		number = random.uniform!uint;
	write(local ~ "/noise", noise);
	git(local, "add", "noise");
	commit(local, "Noise");
	create("alice", "big", "public=on");
	git(local, "push", "-q", remote("alice", "alice/big"), "HEAD:main");
	string big = url ~ "/repos/alice/big/archive?at=main&format=";
	string small = tools ~ "/archive?at=main&format=zip";
	string[] from(size_t address)
	{
		return ["-H", format("X-Real-IP: 192.0.2.%d", address)];
	}

	Program[] slow;
	void take(string user, size_t address, string kind)
	{
		slow ~= start(curl(user) ~ from(address) ~ ["--limit-rate", "1k", "-o", NULL_FILE, big ~ kind]);
	}
	take(VISITOR, 1, "zip");
	take(VISITOR, 1, "tar.gz");
	check("third archive", eventually(() => status(VISITOR, from(1) ~ small) == "429"), "it can start");
	has("why", page(VISITOR, from(1) ~ small), "Visitors can run 2 archives at once, and this address already does.");
	same("pages", status(VISITOR, from(1) ~ tools), "200");
	same("clones", status(VISITOR, from(1) ~ (tools ~ "/info/refs?service=git-upload-pack")), "200");
	same("someone else", status(VISITOR, from(2) ~ small), "200");
	foreach (size_t i; 0 .. 3)
		same("with an account", status("Bob", from(1) ~ small), "200");

	foreach (size_t i; 0 .. 6)
		take("Bob", 1, "zip");
	check("ninth of all", eventually(() => status("alice", small) == "503"), "it can start");
	has("why", page("alice", "-i", small), "Retry-After: 10\r\n");
	same("clones of all", status(VISITOR, from(2) ~ (tools ~ "/info/refs?service=git-upload-pack")), "200");
	foreach (size_t i; 0 .. 3)
		same("visitors of a full server", status(VISITOR, from(3) ~ small), "503");
	foreach (Program program; slow)
		stop(program);
	check("after they ended", eventually(() => status(VISITOR, from(1) ~ small) == "200"), "still refused");
	foreach (size_t i; 0 .. 10)
		same("one after another", status(VISITOR, from(3) ~ small), "200");
}

/// Check that an archive missing something does not look complete.
private void checkBroken()
{
	string repository = data ~ "/repos/alice/tools";
	string blob = git(repository, "rev-parse", "main:notes");
	remove(format("%s/objects/%s/%s", repository, blob[0 .. 2], blob[2 .. $]));
	foreach (size_t i; 0 .. 3)
		foreach (string kind; ["tar.gz", "zip"])
		{
			Ended ended = finish(start(curl(VISITOR) ~ ["-o", NULL_FILE, tools ~ "/archive?at=main&format=" ~ kind]));
			check("cut short", ended.status != 0, "looks complete");
		}
	has("logged", serverLog(), "git archive failed in alice/tools");
}
