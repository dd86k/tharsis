/// Git smart HTTP protocol, for cloning, fetching, and pushing.
module tharsis.transport;

import core.atomic : atomicOp;
import core.thread : Thread;
import std.stdio : File;
import std.typecons : Nullable, nullable;
import std.zlib : HeaderFormat, UnCompress;
import ddhttpd;
import ddlogger;
import tharsis.git : Repository, Service, WireProtocol;
import tharsis.locks : Hold;
import tharsis.stream : ProcessStream;

/// Biggest request body accepted, besides pushes. Same as git http-backend.
enum REQUEST_LIMIT = 10 * 1024 * 1024;

/// Most packs being sent or received at once.
private enum PACKS_MAX = 32;
/// Packs being sent or received.
private shared int packs;

/// Name and password sent by git.
struct Login
{
	string name;
	string password;
}

/// Login from an Authorization header, empty if it is malformed.
Login parseLogin(string header)
{
	import std.base64 : Base64, Base64Exception;
	import std.string : indexOf;
	import std.uni : icmp;
	enum SCHEME = "Basic ";
	if (header.length < SCHEME.length || icmp(header[0 .. SCHEME.length], SCHEME))
		return Login();
	try
	{
		string text = cast(string)Base64.decode(header[SCHEME.length .. $]);
		ptrdiff_t colon = text.indexOf(':');
		return colon < 0 ? Login() : Login(text[0 .. colon], text[colon + 1 .. $]);
	}
	catch (Base64Exception)
		return Login();
}
unittest
{
	assert(parseLogin("Basic ZGQ6YTpi") == Login("dd", "a:b"));
	assert(parseLogin("basic ZGQ6") == Login("dd", ""));
	foreach (string bad; ["", "Basic", "Basic ", "Basic !", "Basic ZGQ=", "Bearer ZGQ6YTpi"])
		assert(parseLogin(bad) == Login(), bad);
}

/// Reply with a 401, which makes git ask its user to log in.
void replyChallenge(ref HTTPRequest req)
{
	req.addHeader("WWW-Authenticate", `Basic realm="Tharsis", charset="UTF-8"`);
	req.reply(HTTPStatus.unauthorized, HTTPReply.staticBuffer("Log in with your Tharsis account.\n"),
		"text/plain; charset=utf-8");
}

/// Service named in a request, or null if git has no such one over HTTP.
Nullable!Service parseService(string name)
{
	switch (name)
	{
	case "git-upload-pack":  return nullable(Service.fetch);
	case "git-receive-pack": return nullable(Service.push);
	default:                 return Nullable!Service();
	}
}

/// Reply with an error and a message that git shows to its user.
void replyRefusal(ref HTTPRequest req, string message, int status = HTTPStatus.forbidden)
{
	req.reply(status, HTTPReply.copyBuffer(message ~ "\n"),
		"text/plain; charset=utf-8");
}

/// Reply with the branches and tags a client can fetch or update.
void replyAdvertisement(ref HTTPRequest req, ref const Repository repo, Service service)
{
	import std.format : format;

	// Pushing only exists in the first protocol
	WireProtocol protocol = service == Service.push ? WireProtocol.v0 :
		parseProtocol(req.header("Git-Protocol"));
	string content = repo.advertise(service, protocol);
	if (protocol == WireProtocol.v0)
	{
		string line = "# service=git-" ~ service ~ "\n";
		content = format!"%04x%s0000%s"(line.length + 4, line, content);
	}
	req.addHeader("Cache-Control", "no-cache");
	req.reply(HTTPStatus.ok, HTTPReply.copyBuffer(content),
		"application/x-git-" ~ service ~ "-advertisement");
}

/// Body of a request to git, kept in a file as it arrives.
final class Upload
{
	/// Write to file what is sent, decompressing it if it is. Has up to limit bytes then.
	this(File file, bool compressed, size_t limit)
	{
		this.file = file;
		this.limit = limit;
		if (compressed)
			inflater = new UnCompress(HeaderFormat.gzip);
	}

	/// Take the next part, as a ddhttpd StreamWriter. Throws a 400 if it is malformed,
	/// or a 413 past the limit.
	ptrdiff_t write(const(ubyte)[] data)
	{
		import std.range : chunks;

		if (inflater is null)
			put(data);
		else
			foreach (const(ubyte)[] part; data.chunks(PART_SIZE))
			{
				waiting ~= part;
				if (waiting.length >= PART_SIZE)
					inflate();
			}
		return data.length;
	}

	/// File to read all of it from. Throws a 400 if some is missing.
	File finish()
	{
		if (inflater)
		{
			inflate();
			if (inflater.empty == false)
				throw new HTTPServerException(HTTPStatus.badRequest);
		}
		// Unlike rewind, tells when the disk is full
		file.flush();
		file.rewind();
		return file;
	}

	/// Close the file.
	void close() { file.close(); }

	/// Bytes so far.
	size_t length() const { return size; }

private:
	/// Bytes to decompress at once. Small, as a few can become a thousand times more,
	/// but Phobos sizes its buffers by the first part, and is slow if that is tiny
	enum size_t PART_SIZE = 4096;

	File file;
	size_t limit;
	size_t size;
	/// Null if it is not compressed
	UnCompress inflater;
	/// What is still to be decompressed
	ubyte[] waiting;

	/// Decompress what is waiting.
	void inflate()
	{
		import std.zlib : ZlibException;
		try
			put(cast(const(ubyte)[])inflater.uncompress(waiting));
		catch (ZlibException)
			throw new HTTPServerException(HTTPStatus.badRequest);
		waiting.length = 0;
		waiting.assumeSafeAppend();
	}

	/// Add to the file.
	void put(const(ubyte)[] data)
	{
		if (data.length > limit - size)
			throw new HTTPServerException(HTTPStatus.contentTooLarge);
		file.rawWrite(data);
		size += data.length;
	}
}
unittest
{
	import std.exception : assertThrown;
	import std.range : chunks;
	import std.zlib : Compress;

	ubyte[] gzip(const(ubyte)[] data)
	{
		Compress deflater = new Compress(HeaderFormat.gzip);
		ubyte[] result = cast(ubyte[])deflater.compress(data).dup;
		return result ~ cast(ubyte[])deflater.flush();
	}
	const(ubyte)[] send(const(ubyte)[] data, bool compressed, size_t limit, size_t part)
	{
		Upload upload = new Upload(File.tmpfile(), compressed, limit);
		scope(exit) upload.close();
		foreach (const(ubyte)[] some; data.chunks(part))
			assert(upload.write(some) == some.length);
		File file = upload.finish();
		return upload.length ? file.rawRead(new ubyte[](upload.length + 1)) : null;
	}
	ubyte[] big = new ubyte[](1_000_000);
	ubyte[] packed = gzip(big);
	foreach (size_t part; [1, 1000, size_t.max])
		assert(send(packed, true, big.length, part) == big);
	assert(send(big, false, big.length, 4096) == big);
	assert(send(null, false, 10, 1).length == 0);
	assertThrown!HTTPServerException(send(packed, true, big.length - 1, 4096));
	assertThrown!HTTPServerException(send(big, false, big.length - 1, 4096));
	assertThrown!HTTPServerException(send(packed[0 .. $ / 2], true, big.length, 4096));
	assertThrown!HTTPServerException(send(cast(const(ubyte)[])"nope", true, 10, 4096));
	assertThrown!HTTPServerException(send(null, true, 10, 1));
}

/// True if a request to service is compressed. Throws a 415 if it is something else.
bool isCompressed(ref HTTPRequest req, Service service)
{
	// Pages of other sites cannot send this type, so they cannot use a login the browser has
	if (req.header("Content-Type") != "application/x-git-" ~ service ~ "-request")
		throw new HTTPServerException(HTTPStatus.unsupportedMediaType);
	string encoding = req.header("Content-Encoding");
	if (encoding.length == 0)
		return false;
	if (encoding != "gzip" && encoding != "x-gzip")
		throw new HTTPServerException(HTTPStatus.unsupportedMediaType);
	return true;
}

/// Reply with what a client asks for, usually a pack. Call ended once git is done, even
/// if this fails.
void replyUploadPack(ref HTTPRequest req, ref const Repository repo, Upload upload, void delegate() ended)
{
	scope(failure) ended();
	File request = upload.finish();
	replyProcess(req, Service.fetch,
		() => repo.uploadPack(request, parseProtocol(req.header("Git-Protocol"))), ended);
}

/// Take what a client pushes as the account called pusher. Release hold once git is
/// done, then call pushed.
void replyReceivePack(ref HTTPRequest req, ref const Repository repo, string pusher, Upload upload, Hold hold,
	void delegate() pushed)
{
	scope(failure) hold.release();
	File request = upload.finish();
	// Git tries its login using an empty request before a big push
	if (upload.length > "0000".length)
		logInfo("%s sent %d bytes to push to %s", pusher, upload.length, repo.name);
	replyProcess(req, Service.push, () => repo.receivePack(request, pusher), ()
	{
		hold.release();
		pushed();
	});
}

/// Protocol to answer a Git-Protocol header or GIT_PROTOCOL with, "key=value" items split by colons.
WireProtocol parseProtocol(string header)
{
	import std.algorithm.iteration : splitter;
	foreach (string item; header.splitter(':'))
		if (item == "version=2")
			return WireProtocol.v2;
	return WireProtocol.v0;
}
unittest
{
	assert(parseProtocol(null) == WireProtocol.v0);
	assert(parseProtocol("version=1") == WireProtocol.v0);
	assert(parseProtocol("version=2") == WireProtocol.v2);
	assert(parseProtocol("x:version=2:y=z") == WireProtocol.v2);
}

private:

/// Reply with the output of a process answering for service. Call after, unless null,
/// once it ended. Throws a 503 when too many run.
void replyProcess(ref HTTPRequest req, Service service, scope ProcessStream delegate() start,
	void delegate() after = null)
{
	if (atomicOp!"+="(packs, 1) > PACKS_MAX)
	{
		atomicOp!"-="(packs, 1);
		throw new HTTPServerException(HTTPStatus.serviceUnavailable);
	}
	ProcessStream stream;
	{
		scope(failure) atomicOp!"-="(packs, 1);
		stream = start();
	}
	void ended()
	{
		atomicOp!"-="(packs, 1);
		if (after)
			after();
	}
	void finish()
	{
		scope(exit) ended();
		stream.finish();
	}
	void done()
	{
		// Killing git in the middle of a push leaves its temporary objects around
		if (service == Service.push && stream.isOver == false)
		{
			Thread thread = new Thread(&finish);
			thread.isDaemon = true;
			thread.start();
			return;
		}
		scope(exit) ended();
		stream.stop();
	}
	req.addHeader("Cache-Control", "no-cache");
	req.replyStream(HTTPStatus.ok, &stream.read,
		"application/x-git-" ~ service ~ "-result", -1, &done);
}
