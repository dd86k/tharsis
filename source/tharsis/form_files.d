/// Files sent in a form, kept on the disk as they arrive.
module tharsis.form_files;

import std.digest.sha : SHA256;
import std.stdio : File;
import ddhttpd : HTTPServerException, HTTPStatus, MultipartParser, MultipartPart;

/// Most files in a form.
enum size_t FORM_FILES_MAX = 100;

/// File out of a form.
struct SentFile
{
	/// Name as sent, which can be anything.
	string name;
	/// Where it is for now.
	string path;
	ulong size;
	/// Lowercase digits.
	string sha256;
}

/// Takes the files out of a form as it arrives. Other fields are dropped.
final class FormFiles
{
	/// Files of a form with this Content-Type go to the paths that newPath gives. Throws a
	/// 415 if it is not one with files.
	this(string contentType, string delegate() newPath)
	{
		this.newPath = newPath;
		parser = new MultipartParser(contentType).onPart(&start).onData(&store).onEnd(&end);
	}

	/// Take the next part, as a ddhttpd StreamWriter. Throws a 400 if it is malformed, or a
	/// 413 if there are too many files.
	ptrdiff_t write(const(ubyte)[] data) { return parser.write(data); }

	/// The files. Throws a 400 if the end is missing.
	SentFile[] finish()
	{
		parser.finish();
		return files;
	}

	/// Remove the files still where they arrived.
	void discard()
	{
		import std.exception : ErrnoException;
		import std.file : exists, remove;
		try
			file.close();
		catch (ErrnoException) {} // Writes what is left first, which a full disk refuses
		foreach (ref SentFile sent; files)
			if (exists(sent.path))
				remove(sent.path);
	}

private:
	string delegate() newPath;
	MultipartParser parser;
	SentFile[] files;
	/// The last of files while it arrives, closed in other fields
	File file;
	SHA256 digest;

	/// Start a field or file.
	void start(ref const(MultipartPart) part)
	{
		// Browsers send a nameless file when none was chosen
		if (part.filename.length == 0)
			return;
		if (files.length == FORM_FILES_MAX)
			throw new HTTPServerException(HTTPStatus.contentTooLarge, "Too many files at once");
		string path = newPath();
		file = File(path, "wb");
		files ~= SentFile(part.filename, path);
		digest.start();
	}

	/// Add to the current file, if any.
	void store(const(ubyte)[] data)
	{
		if (file.isOpen == false)
			return;
		file.rawWrite(data);
		digest.put(data);
		files[$ - 1].size += data.length;
	}

	/// End the current file, if any.
	void end()
	{
		import std.digest : LetterCase, toHexString;
		if (file.isOpen == false)
			return;
		// Tells when the disk is full
		file.close();
		files[$ - 1].sha256 = digest.finish().toHexString!(LetterCase.lower).idup;
	}
}
unittest
{
	import std.conv : text;
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;
	import std.exception : assertThrown, ErrnoException;
	import std.file : dirEntries, mkdir, read, rmdirRecurse, SpanMode, tempDir;
	import std.path : buildPath;
	import std.process : thisProcessID;
	import std.range : chunks;
	import std.string : representation;

	string folder = buildPath(tempDir, text("tharsis-form-files-", thisProcessID));
	mkdir(folder);
	scope(exit) rmdirRecurse(folder);
	enum TYPE = "multipart/form-data; boundary=xx";
	size_t count;
	string newPath() { return buildPath(folder, text(count++)); }
	FormFiles send(string form, size_t part)
	{
		FormFiles files = new FormFiles(TYPE, &newPath);
		scope(failure) files.discard();
		foreach (const(ubyte)[] some; form.representation.chunks(part))
			assert(files.write(some) == some.length);
		files.finish();
		return files;
	}
	string file(string name, string content)
	{
		return "--xx\r\nContent-Disposition: form-data; name=\"files\"; filename=\"" ~ name ~
			"\"\r\n\r\n" ~ content ~ "\r\n";
	}
	enum FIELD = "--xx\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nvalue\r\n";
	enum END = "--xx--\r\n";

	string[] contents = ["hello", "", "a\0\r\n\r\nb", new string(5000)];
	string form = FIELD;
	foreach (string content; contents)
		form ~= file("a\u2028b", content) ~ FIELD ~ file("", "");
	foreach (size_t part; [1, 7, size_t.max])
	{
		FormFiles files = send(form ~ END, part);
		SentFile[] sent = files.finish();
		assert(sent.length == contents.length);
		foreach (size_t i, string content; contents)
		{
			assert(sent[i].name == "a\u2028b" && sent[i].size == content.length);
			assert(cast(string)read(sent[i].path) == content);
			assert(sent[i].sha256 == sha256Of(content).toHexString!(LetterCase.lower));
		}
		files.discard();
		assert(dirEntries(folder, SpanMode.shallow).empty);
	}

	string many;
	foreach (size_t i; 0 .. FORM_FILES_MAX + 1)
		many ~= file("n", "");
	foreach (string bad; [null, file("n", "a") ~ file("n", "cut"), file("n", "a") ~ "--xx?", many ~ END])
		assertThrown!HTTPServerException(send(bad, 100));
	assertThrown!HTTPServerException(new FormFiles("text/plain", &newPath));
	assert(dirEntries(folder, SpanMode.shallow).empty);

	version (linux)
	{
		import std.file : symlink;
		string fullPath()
		{
			string path = newPath();
			symlink("/dev/full", path);
			return path;
		}
		FormFiles full = new FormFiles(TYPE, &fullPath);
		assertThrown!ErrnoException(full.write(file("n", new string(100_000)).representation));
		full.discard();
		assert(dirEntries(folder, SpanMode.shallow).empty);
	}
}
