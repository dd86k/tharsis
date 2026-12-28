/// Downloads of all files of a commit, packed by git while they are sent.
module tharsis.archive;

import core.atomic : atomicOp;
import std.typecons : Nullable, nullable;
import ddhttpd;
import ddlogger;
import tharsis.git : ArchiveFormat, Repository;
import tharsis.limits : VisitorSlot;
import tharsis.parts : Target;
import tharsis.stream : ProcessStream;

/// Most archives being sent at once. Apart from clones, so that neither can use up the other.
private enum ARCHIVES_MAX = 8;
/// Archives being sent.
private shared int archives;

/// Format named in a request, or null if there is no such one.
Nullable!ArchiveFormat parseFormat(string name)
{
	switch (name)
	{
	case ArchiveFormat.tarGz: return nullable(ArchiveFormat.tarGz);
	case ArchiveFormat.zip:   return nullable(ArchiveFormat.zip);
	default:                  return Nullable!ArchiveFormat();
	}
}
unittest
{
	assert(parseFormat("tar.gz").get == ArchiveFormat.tarGz);
	assert(parseFormat("zip").get == ArchiveFormat.zip);
	foreach (string bad; [null, "", "tar", "ZIP", "--output=x"])
		assert(parseFormat(bad).isNull, bad);
}

/// Reply with the files of target. Releases slot after, unless it is null. Throws a 503
/// when too many are being sent.
void replyArchive(ref HTTPRequest req, ref const Repository repo, Target target, ArchiveFormat format,
	VisitorSlot slot)
{
	void ended()
	{
		atomicOp!"-="(archives, 1);
		if (slot)
			slot.release();
	}
	if (atomicOp!"+="(archives, 1) > ARCHIVES_MAX)
	{
		ended();
		req.addHeader("Retry-After", "10");
		throw new HTTPServerException(HTTPStatus.serviceUnavailable,
			"Too many archives are being downloaded, try again in a moment");
	}
	string repository = repo.name;
	string name = archiveName(repository, target.name);
	ProcessStream stream;
	{
		scope(failure) ended();
		stream = repo.archive(target.commit, format, name);
	}
	void done()
	{
		scope(exit) ended();
		stream.stop();
	}
	ptrdiff_t read(ubyte[] buffer)
	{
		ptrdiff_t count = stream.read(buffer);
		if (count != 0 || stream.stop() == 0)
			return count;
		// Dropped, as it would look complete otherwise
		logWarning("git archive failed in %s", repository);
		return STREAM_ABORT;
	}
	req.addHeader("X-Content-Type-Options", "nosniff")
		.addHeader("Cache-Control", "private, no-cache")
		.addHeader("Content-Disposition", `attachment; filename="` ~ name ~ "." ~ format ~ `"`);
	req.replyStream(HTTPStatus.ok, &read, format == ArchiveFormat.zip ? "application/zip" : "application/gzip",
		-1, &done);
}

private:

/// Name for the archive of a revision without its extension, and for the folder in it. Safe
/// to put in quotes.
string archiveName(string repository, string revision)
{
	import std.algorithm.searching : canFind;
	import std.ascii : isAlphaNum;
	import std.path : baseName;
	char[] name = (baseName(repository) ~ "-" ~ revision).dup;
	foreach (ref char c; name)
		if (isAlphaNum(c) == false && "-_.+".canFind(c) == false)
			c = '-';
	return name.idup;
}
unittest
{
	assert(archiveName("alice/tools", "v1.0+rc_1") == "tools-v1.0+rc_1");
	assert(archiveName("tools", "caf\u00e9/<a> \"b\"") == "tools-caf----a---b-");
}
