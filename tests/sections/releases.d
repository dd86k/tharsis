/// Releases made out of tags, and their files.
module sections.releases;

import std.algorithm.searching : canFind, count;
import std.array : replicate, split;
import std.file : dirEntries, DirEntry, exists, read, rename, SpanMode, write;
import std.format : format;
import harness;

/// Address of the repository.
private string tools;
/// Folder of the repository.
private string disk;

///
void testReleases()
{
	serveForge("--max-upload", "20");
	create("alice", "tools", "public=on");
	tools = url ~ "/repos/alice/tools";
	disk = data ~ "/repos/alice/tools";
	string local = makeLocal();
	string origin = remote("alice", "alice/tools");
	has("no tags", page("alice", tools ~ "/releases/new"), "git push origin v1.0");
	git(local, "tag", "v1");
	git(local, "tag", "-a", "-m", "Second", "x/v2");
	ok("push", "git", "-C", local, "push", "-q", origin, "HEAD:main", "v1", "x/v2");

	checkCreating();
	checkFiles();
	checkRefusals();
	checkBigFiles();
	checkEditing();
	checkMoving(local, origin);
	checkDeleting();
}

/// Status of a form about a release sent as user.
private string send(string user, string path, string fields)
{
	return status(user, "-d", fields, tools ~ "/releases/" ~ path);
}

/// Status of uploading to the first release as user, with the forms of curl.
private string upload(string user, string[] forms...)
{
	string[] options;
	foreach (string form; forms)
		options ~= ["-F", form];
	return status(user, options ~ (tools ~ "/releases/1/files"));
}

/// Number of files on the disk for releases.
private size_t stored()
{
	string folder = disk ~ "/release-files";
	size_t files;
	if (exists(folder))
		foreach (DirEntry entry; dirEntries(folder, SpanMode.shallow))
			files++;
	return files;
}

/// Check that nothing is left of uploads.
private void checkLeftovers(string name)
{
	foreach (DirEntry entry; dirEntries(data ~ "/repos", SpanMode.shallow))
		check(name, entry.name.canFind(".upload-") == false, "left " ~ entry.name);
}

/// Check making releases out of tags.
private void checkCreating()
{
	string releases = tools ~ "/releases";
	has("none yet", page(VISITOR, releases), "None here.");
	lacks("no button for visitors", page(VISITOR, releases), "New release");
	has("link from tags", page("alice", tools ~ "/refs"), "/releases/new?tag=x/v2\">Create release");
	lacks("no link for visitors", page(VISITOR, tools ~ "/refs"), "Create release");
	has("tag is chosen", page("alice", releases ~ "/new?tag=x/v2"), `<option value="x/v2" selected>`);
	same("form as visitor", status(VISITOR, releases ~ "/new?tag=v1"),
		format("303 %s/login?next=/repos/alice/tools/releases/new%%3Ftag%%3Dv1", url));
	same("form as user", status("Bob", releases ~ "/new"), "403");
	same("create as user", send("Bob", "new", "tag=v1"), "403");
	foreach (string tag; ["", "gone", "main", "refs/tags/v1"])
		same(format("release of '%s'", tag), send("alice", "new", "title=x&tag=" ~ tag), "400");
	same("long title", send("alice", "new", "tag=v1&title=" ~ "x".replicate(201)), "400");

	same("create", send("alice", "new", "tag=v1&notes=[file](file) <script>"), format("303 %s/1", releases));
	same("create again", send("alice", "new", "tag=v1"), "400");
	same("create with a slash", send("alice", "new", "tag=x/v2&title=<b>Two</b>"), format("303 %s/2", releases));
	string content = page(VISITOR, releases ~ "/1");
	has("named like the tag", content, `<h1><a href="/repos/alice/tools/releases/1">v1</a></h1>`);
	has("notes link into the tag", content, `href="/repos/alice/tools/files?at=v1&amp;path=file"`);
	lacks("notes are safe", content, "<script>");
	lacks("no forms for visitors", content, "/releases/1/");
	content = page(VISITOR, releases);
	has("title is text", content, "&lt;b&gt;Two&lt;/b&gt;");
	check("newest first", content.split("releases/2\"")[0].canFind("releases/1\"") == false, "is not");
	has("latest on the summary", page(VISITOR, tools), `<dt>Latest release:</dt><dd><a href="/repos/alice/tools/releases/2">`);
	has("link from the tag", page(VISITOR, tools ~ "/refs"), `/releases/1">Release</a>`);
	foreach (string path; ["0", "3", "x", "-1", "99999999999999999999", "1/missing", "1/.."])
		check("no release " ~ path, ["404", "400"].canFind(status(VISITOR, "--path-as-is", releases ~ "/" ~ path)),
			"there is one");
}

/// Check uploading and downloading.
private void checkFiles()
{
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;

	string first = tools ~ "/releases/1";
	string binary = work ~ "/tool.bin";
	ubyte[] content;
	foreach (size_t i; 0 .. 100_000)
		content ~= cast(ubyte)(i * i >> 3);
	content ~= cast(const(ubyte)[])"\r\n--\r\n----";
	write(binary, content);
	string page_ = work ~ "/page.html";
	write(page_, "<script>alert(1)</script>");
	write(work ~ "/empty", "");

	string done = "303 " ~ first;
	same("upload", upload("alice", "files=@" ~ binary, "note=ignored", "files=@" ~ page_), done);
	same("upload an empty one", upload("alice", "files=@" ~ work ~ "/empty"), done);
	same("upload an odd name", upload("alice", "files=@" ~ page_ ~ ";filename=Café & (1)%2f.zip"), done);
	same("files on the disk", format("%d", stored()), "4");
	string listing = page(VISITOR, first);
	has("digest", listing, sha256Of(content).toHexString!(LetterCase.lower).idup);
	has("link", listing, `href="/repos/alice/tools/releases/1/tool.bin">tool.bin</a>`);
	has("odd link", listing, `releases/1/Caf%C3%A9%20%26%20%281%29%252f.zip">Café &amp; (1)%2f.zip</a>`);

	string got = work ~ "/got";
	same("download", status(VISITOR, first ~ "/tool.bin"), "200");
	run(["curl", "-q", "-s", "-o", got, first ~ "/tool.bin"]);
	check("same content", read(got) == content, "it differs");
	same("download an odd name", page(VISITOR, first ~ "/Caf%C3%A9%20%26%20%281%29%252f.zip"),
		"<script>alert(1)</script>");
	same("download an empty one", page(VISITOR, "-w", "%{http_code}", first ~ "/empty"), "200");
	string headers = page(VISITOR, "-D", "-", "-o", NULL_FILE, first ~ "/page.html");
	foreach (string header; ["Content-Type: application/octet-stream", "Content-Length: 25",
		"X-Content-Type-Options: nosniff", "Content-Disposition: attachment; filename*=UTF-8''page.html", "sandbox"])
		has("never a page", headers, header);
	has("only headers", page(VISITOR, "-I", first ~ "/tool.bin"), format("Content-Length: %d", content.length));
	same("other release", status(VISITOR, tools ~ "/releases/2/tool.bin"), "404");
	checkLeftovers("after uploads");
}

/// Check uploads that nothing comes of.
private void checkRefusals()
{
	string file = "files=@" ~ work ~ "/page.html";
	string address = tools ~ "/releases/1/files";
	same("as visitor", upload(VISITOR, file), format("303 %s/login?next=/repos", url));
	same("as user", upload("Bob", file), "403");
	same("from another site", status("alice", "-H", "Origin: https://evil", "-F", file, address), "403");
	same("to a missing release", status("alice", "-F", file, tools ~ "/releases/9/files"), "404");
	same("to a missing repository", status("alice", "-F", file, url ~ "/repos/alice/no/releases/1/files"), "404");
	same("other form", status("alice", "-d", "files=x", address), "415");
	same("nothing", upload("alice", "files=;filename="), "400");
	same("no files", upload("alice", "note=x"), "400");
	same("cut short", status("alice", "-H", "Content-Type: multipart/form-data; boundary=x", "--data-binary",
		"--x\r\nContent-Disposition: form-data; name=\"files\"; filename=\"cut\"\r\n\r\ncut", address), "400");
	foreach (string name; ["a/b", "..", " a", "a\tb", "a\u2028b"])
		same(format("called '%s'", name), upload("alice", file ~ `;filename="` ~ name ~ `"`), "400");
	has("taken name", page("alice", "-F", file ~ ";filename=new", "-F", file, address),
		"There already is a file called page.html");
	same("same name twice", upload("alice", file ~ ";filename=new", file ~ ";filename=new"), "400");
	same("nothing was added", format("%d", stored()), "4");
	same("refused before it is sent", page("Bob", "-F", file, "-H", "Expect: 100-continue", "--expect100-timeout",
		"60", "-o", NULL_FILE, "-w", "%{http_code} %{size_upload}", address), "403 0");
	checkLeftovers("after refusals");
}

/// Check that uploads are not kept in memory, and have a limit.
private void checkBigFiles()
{
	import std.stdio : File;

	string huge = work ~ "/huge";
	void resize(size_t size)
	{
		File file = File(huge, "wb");
		file.seek(size - 1);
		file.rawWrite("\0");
	}
	string address = tools ~ "/releases/1/files";
	resize(21 << 20);
	has("too big", page("alice", "-F", "files=@" ~ huge, "-H", "Expect: 100-continue", "--expect100-timeout", "60",
		"-w", "%{http_code} %{size_upload}", address), "413 0");
	string content = page("alice", "-F", "files=@" ~ huge, "-H", "Expect: 100-continue", "--expect100-timeout", "60",
		address);
	has("told the limit", content, "Only 20.0 MiB can be uploaded at once");
	same("too big without a length", status("alice", "-H", "Transfer-Encoding: chunked", "-F", "files=@" ~ huge,
		address), "413");
	checkLeftovers("after a big one");

	resize(19 << 20);
	version (linux)
	{
		size_t before = serverMemory();
		same("big", upload("alice", "files=@" ~ huge), format("303 %s/releases/1", tools));
		string got = work ~ "/huge.got";
		run(["curl", "-q", "-s", "-o", got, tools ~ "/releases/1/huge"]);
		check("same big content", read(got) == read(huge), "it differs");
		size_t more = serverMemory() - before;
		check("memory of a big upload", more < 10, format("%d MiB more", more));

		Program slow = start(curl("alice") ~ ["--limit-rate", "100k", "-F", "files=@" ~ huge ~ ";filename=slow",
			address]);
		check("slow upload", eventually(() => serverUploads() == 1), "it never started");
		stop(slow);
		check("lost upload", eventually(() => serverUploads() == 0), "it is still open");
		checkLeftovers("after a lost one");
		send("alice", "1/delete-file", "file=huge&confirm=on");
	}
	same("back to before", format("%d", stored()), "4");
}

/// Check changing titles and notes, and who can.
private void checkEditing()
{
	string first = tools ~ "/releases/1";
	same("edit", send("alice", "1/edit", "title=First&notes=%0AHello"), "303 " ~ first);
	string content = page("alice", first);
	has("new title", content, "First</a></h1>");
	has("new notes", content, "<p>Hello</p>");
	has("title in the form", content, `name="title" value="First"`);
	status("alice", "-d", "title=Bug", tools ~ "/issues/new");
	same("edit with a reference", send("alice", "1/edit", "title=First&notes=Fixes+%231"), "303 " ~ first);
	has("reference in notes", page("alice", first),
		`Fixes <a href="/repos/alice/tools/issues/1" title="Bug (open)">#1</a>`);
	same("no title", send("alice", "1/edit", "title="), "400");
	same("edit as user", send("Bob", "1/edit", "title=x"), "403");
	same("edit from another site", status("alice", "-H", "Origin: https://evil", "-d", "title=x", first ~ "/edit"),
		"403");
	status("alice", "-d", "public=on&name=Bob&access=write", tools ~ "/settings");
	same("edit as member", send("Bob", "1/edit", "title=Theirs"), "303 " ~ first);
	same("upload as member", upload("Bob", "files=@" ~ work ~ "/page.html;filename=theirs"), "303 " ~ first);
}

/// Check that releases stay with their repository, and without their tag.
private void checkMoving(string local, string origin)
{
	same("rename", status("alice", "-d", "name=kit", tools ~ "/settings/rename"),
		format("303 %s/repos/alice/kit/settings?saved=1", url));
	same("file of a renamed one", status(VISITOR, url ~ "/repos/alice/kit/releases/1/tool.bin"), "200");
	create("alice", "tools", "public=on");
	same("another of the old name", status(VISITOR, tools ~ "/releases/1"), "404");
	status("alice", "-d", "confirm=on", tools ~ "/settings/delete");
	status("alice", "-d", "name=tools", url ~ "/repos/alice/kit/settings/rename");

	status("alice", "-d", "name=fork", tools ~ "/fork");
	check("forked", eventually(() => status("alice", url ~ "/repos/alice/fork") == "200"), "it never was");
	has("forks have none", page("alice", url ~ "/repos/alice/fork/releases"), "None here.");

	ok("delete the tag", "git", "-C", local, "push", "-q", origin, ":refs/tags/v1");
	has("tag is gone", page(VISITOR, tools ~ "/releases/1"), "v1, a tag that is gone.");
	same("files stay", status(VISITOR, tools ~ "/releases/1/tool.bin"), "200");

	status("alice", "-d", "x=y", tools ~ "/settings");
	same("private file as visitor", status(VISITOR, tools ~ "/releases/1/tool.bin")[0 .. 3], "303");
	same("private file as user", status("carol", tools ~ "/releases/1/tool.bin"), "404");
	same("private file as member", status("Bob", tools ~ "/releases/1/tool.bin"), "200");
}

/// Check deleting files and releases.
private void checkDeleting()
{
	string first = tools ~ "/releases/1";
	same("delete without a tick", send("alice", "1/delete-file", "file=tool.bin"), "400");
	same("delete a missing file", send("alice", "1/delete-file", "file=no&confirm=on"), "400");
	same("delete a file as user", send("carol", "1/delete-file", "file=tool.bin&confirm=on"), "404");
	same("delete a file", send("alice", "1/delete-file", "file=tool.bin&confirm=on"), "303 " ~ first);
	same("file is gone", status("alice", first ~ "/tool.bin"), "404");
	same("on the disk too", format("%d", stored()), "4");
	same("upload it again", upload("alice", "files=@" ~ work ~ "/tool.bin"), "303 " ~ first);
	same("delete release without a tick", send("alice", "1/delete", ""), "400");
	same("delete release", send("alice", "1/delete", "confirm=on"), format("303 %s/releases", tools));
	same("release is gone", status("alice", first), "404");
	same("nothing on the disk", format("%d", stored()), "0");
	send("alice", "2/delete", "confirm=on");
	same("release the other tag again", send("alice", "new", "tag=x/v2"), format("303 %s/releases/3", tools));
}
