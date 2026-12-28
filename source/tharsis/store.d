/// Folders of repositories.
module tharsis.store;

import std.datetime.systime : Clock, SysTime;
import std.file : dirEntries, DirEntry, exists, isDir, SpanMode;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath;
import std.stdio : File;
import std.typecons : Nullable, nullable;
import tharsis.accounts : Account;
import tharsis.git : BranchName, Description, Repository;

/// Name for a new repository, which is also its folder.
struct RepositoryName
{
	private string name;

	/// Name from text, or null if it has other than letters, digits, and inner "-_.".
	static Nullable!RepositoryName parse(string text)
	{
		import std.algorithm.searching : canFind;
		import std.ascii : isAlphaNum;
		// Windows drops dots at the end
		if (text.length == 0 || text.length > 100 || isAlphaNum(text[0]) == false || text[$ - 1] == '.')
			return Nullable!RepositoryName();
		foreach (char c; text)
			if (isAlphaNum(c) == false && "-_.".canFind(c) == false)
				return Nullable!RepositoryName();
		return nullable(RepositoryName(text));
	}

	///
	string toString() const { return name; }
}

/// Create a folder. False if something is there already.
private bool tryMkdir(string path)
{
	import std.file : FileException, mkdir;
	try
		mkdir(path);
	catch (FileException ex)
	{
		if (exists(path))
			return false;
		throw ex;
	}
	return true;
}

/// Folder of deleted repositories, inside of the store to be on the same disk.
/// Neither accounts nor repositories can have this name.
private enum TRASH = ".trash";
/// Days for which deleted repositories can be brought back.
enum int TRASH_DAYS = 30;
/// Folder of repositories still being copied, next to that of the deleted.
private enum UNFINISHED = ".unfinished";
/// Start of the names of files still arriving, next to the folders of accounts.
private enum UPLOAD = ".upload-";

/// Repository being copied, whose name is taken but does not find it yet.
struct PendingRepository
{
	/// Full name.
	string name;
	/// Empty folder keeping the name.
	private string path;
	/// Folder it is made in.
	private string draft;

	/// Copy source. Can take long.
	void copyFrom(ref const Repository source, Description description) const
	{
		import std.file : mkdirRecurse;
		import std.path : dirName;
		mkdirRecurse(dirName(draft));
		Repository(name, draft).copyFrom(source, description);
	}

	/// Make it a repository like others.
	void publish() const
	{
		import std.file : rename, rmdir;
		// Windows cannot rename over a folder
		rmdir(path);
		rename(draft, path);
	}

	/// Remove what is there. Calls forget with the full name before giving it up.
	void cancel(scope void delegate(string) forget) const
	{
		import std.file : rmdir, rmdirRecurse;
		scope(exit)
			if (exists(path))
				rmdir(path);
		scope(exit) forget(name);
		if (exists(draft))
			rmdirRecurse(draft);
	}
}

/// Folder in the trash, holding a deleted repository.
struct Trashed
{
	///
	string path;
	/// When it was deleted.
	SysTime time;

	/// Parse the path of a folder, or null if its name is not one that trash gives.
	private static Nullable!Trashed parse(string path)
	{
		import std.algorithm.searching : all, findSplit;
		import std.ascii : isDigit;
		import std.datetime.date : DateTimeException;
		import std.utf : byCodeUnit;
		string name = baseName(path);
		string number = name.findSplit("-")[2];
		string text = number.length ? name[0 .. $ - number.length - 1] : name;
		// Other forms of a time are from someone else
		if (text.length != "20261226T212200Z".length || text[$ - 1] != 'Z' ||
			number.byCodeUnit.all!isDigit == false)
			return Nullable!Trashed();
		try
			return nullable(Trashed(path, SysTime.fromISOString(text)));
		catch (DateTimeException)
			return Nullable!Trashed();
	}

	/// Remove it for good.
	void remove() const
	{
		import std.file : rmdirRecurse;
		// Files of git are read-only, which Windows does not remove
		version (Windows)
		{
			import core.sys.windows.windows : FILE_ATTRIBUTE_NORMAL;
			import std.file : setAttributes;
			foreach (DirEntry entry; dirEntries(path, SpanMode.depth, false))
				if (entry.isSymlink == false && entry.isFile)
					setAttributes(entry.name, FILE_ATTRIBUTE_NORMAL);
		}
		rmdirRecurse(path);
	}
}

/// Folder whose direct children can be repositories.
/// NOTE: Those changing a repository have to own it first, see tharsis.locks.
struct RepositoryStore
{
	private string root;
	/// Start of repository names, like "alice/"
	private string prefix;
	/// Folder that this one is part of, if any
	private string top;

	/// Use the folder at path. Throws if it is not one.
	static RepositoryStore open(string path)
	{
		string root = buildNormalizedPath(absolutePath(path));
		if (exists(root) == false || isDir(root) == false)
			throw new Exception("Not a folder: " ~ root);
		return RepositoryStore(root);
	}

	/// Repositories of an account, in a folder of its own that can be missing.
	RepositoryStore ownedBy(ref const Account owner) const
	{
		return RepositoryStore(buildPath(root, owner.name), owner.name ~ "/", root);
	}

	/// Name with that of the owner, if any.
	string fullName(RepositoryName name) const { return prefix ~ name.toString(); }

	/// Repositories sorted by name.
	Repository[] list() const
	{
		import std.algorithm.sorting : sort;
		import std.uni : icmp;
		Repository[] found;
		if (exists(root) == false)
			return found;
		foreach (DirEntry entry; dirEntries(root, SpanMode.shallow))
		{
			Nullable!Repository repo = find(baseName(entry.name));
			if (repo.isNull == false)
				found ~= repo.get;
		}
		found.sort!((ref const Repository a, ref const Repository b) =>
			icmp(a.name, b.name) < 0);
		return found;
	}

	/// Repository in the folder called name, or null if there is none.
	Nullable!Repository find(string name) const
	{
		if (name.length == 0 || name[0] == '.' || baseName(name) != name)
			return Nullable!Repository();
		string path = buildPath(root, name);
		// A .git file points elsewhere, for worktrees and submodules
		string dotGit = buildPath(path, ".git");
		if (exists(dotGit))
			return nullable(Repository(prefix ~ name, dotGit));
		if (exists(buildPath(path, "HEAD")) && exists(buildPath(path, "objects")) &&
			exists(buildPath(path, "refs")))
			return nullable(Repository(prefix ~ name, path));
		return Nullable!Repository();
	}

	/// Create an empty repository, or null if something has this name already.
	/// Call prepare with its full name once taken, before the repository can be found.
	Nullable!Repository create(RepositoryName name, BranchName branch, Description description,
		scope void delegate(string) prepare) const
	{
		import std.file : mkdirRecurse, rmdirRecurse;
		string path = buildPath(root, name.toString());
		mkdirRecurse(root);
		if (tryMkdir(path) == false)
			return Nullable!Repository();
		scope(failure) rmdirRecurse(path);
		Repository repo = Repository(fullName(name), path);
		prepare(repo.name);
		repo.create(branch, description);
		return nullable(repo);
	}

	/// Take the name of a repository to copy, or null if something has it already.
	/// Calls prepare like create does.
	Nullable!PendingRepository reserve(RepositoryName name, scope void delegate(string) prepare) const
	{
		import std.file : mkdirRecurse, rmdir;
		string path = buildPath(root, name.toString());
		mkdirRecurse(root);
		if (tryMkdir(path) == false)
			return Nullable!PendingRepository();
		scope(failure) rmdir(path);
		string full = fullName(name);
		prepare(full);
		return nullable(PendingRepository(full, path, buildPath(top ? top : root, UNFINISHED, full)));
	}

	/// Remove copies and uploads that were being made for accounts when the server stopped.
	void cleanUp() const
	{
		import std.algorithm.searching : startsWith;
		import std.file : remove, rmdir, rmdirRecurse;
		foreach (DirEntry entry; dirEntries(root, SpanMode.shallow))
			if (baseName(entry.name).startsWith(UPLOAD))
				remove(entry.name);
		string drafts = buildPath(root, UNFINISHED);
		if (exists(drafts) == false)
			return;
		foreach (DirEntry owner; dirEntries(drafts, SpanMode.shallow))
			foreach (DirEntry draft; dirEntries(owner.name, SpanMode.shallow))
			{
				string path = buildPath(root, baseName(owner.name), baseName(draft.name));
				if (exists(path) && dirEntries(path, SpanMode.shallow).empty)
					rmdir(path);
			}
		rmdirRecurse(drafts);
	}

	/// Rename the repository called name, or null if something is called newName already.
	/// Call move with the old and new full names before, and the reverse if this fails.
	Nullable!Repository rename(string name, RepositoryName newName,
		scope void delegate(string, string) move) const
	{
		static import std.file;
		string path = buildPath(root, newName.toString());
		if (exists(path))
			return Nullable!Repository();
		string from = prefix ~ name;
		string to = fullName(newName);
		move(from, to);
		scope(failure) move(to, from);
		std.file.rename(buildPath(root, name), path);
		return find(newName.toString());
	}

	/// Move a repository of this store, or of an account in it, to the trash. Its new path.
	string trash(ref const Repository repo) const
	{
		static import std.file;
		import core.time : Duration;
		import std.conv : text;
		import std.datetime.timezone : UTC;
		import std.path : dirName;

		SysTime now = Clock.currTime(UTC());
		now.fracSecs = Duration.zero;
		string time = buildPath(root, TRASH, now.toISOString());
		string folder = time;
		std.file.mkdirRecurse(dirName(folder));
		// Others can be deleting too
		for (size_t i = 2; tryMkdir(folder) == false; i++)
			folder = text(time, "-", i);
		scope(failure) std.file.rmdirRecurse(folder);
		string path = buildPath(folder, repo.name);
		std.file.mkdirRecurse(dirName(path));
		std.file.rename(buildPath(root, repo.name), path);
		return path;
	}

	/// Create an empty file on the disk of this store, gone once closed.
	File temporaryFile() const
	{
		version (Posix)
		{
			import std.file : remove;
			string path = temporaryPath();
			File file = File(path, "w+b");
			// It stays around while open
			remove(path);
			return file;
		}
		else
			// NOTE: On the disk for temporary files, as others cannot be removed while open
			return File.tmpfile();
	}

	/// New path for a file on the disk of this store, which is removed at the next start.
	string temporaryPath() const
	{
		import std.uuid : randomUUID;
		return buildPath(root, UPLOAD ~ randomUUID().toString());
	}

	/// What is in the trash, besides anything put there by others.
	Trashed[] trashed() const
	{
		Trashed[] found;
		string folder = buildPath(root, TRASH);
		if (exists(folder) == false)
			return found;
		foreach (DirEntry entry; dirEntries(folder, SpanMode.shallow))
		{
			if (entry.isSymlink || entry.isDir == false)
				continue;
			Nullable!Trashed old = Trashed.parse(entry.name);
			if (old.isNull == false)
				found ~= old.get;
		}
		return found;
	}

	/// Remove the folder. False if there is still something in it.
	bool remove() const
	{
		import std.file : rmdir;
		if (exists(root) == false)
			return true;
		if (dirEntries(root, SpanMode.shallow).empty == false)
			return false;
		rmdir(root);
		return true;
	}
}
unittest
{
	import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
	import std.process : thisProcessID;
	import std.conv : text;

	string root = buildPath(tempDir, text("tharsis-store-", thisProcessID));
	mkdirRecurse(buildPath(root, "work", ".git"));
	scope(exit) rmdirRecurse(root);
	mkdirRecurse(buildPath(root, "Bare.git", "objects"));
	mkdirRecurse(buildPath(root, "Bare.git", "refs"));
	write(buildPath(root, "Bare.git", "HEAD"), "ref: refs/heads/main\n");
	mkdirRecurse(buildPath(root, "plain"));

	RepositoryStore store = RepositoryStore.open(root);
	Repository[] repos = store.list();
	assert(repos.length == 2);
	assert(repos[0].name == "Bare.git");
	assert(repos[1].name == "work");
	foreach (string bad; ["", ".", "..", ".git", "plain", "work/.git", "/work", "../work"])
		assert(store.find(bad).isNull, bad);

	// Creating
	import std.exception : assertThrown;
	RepositoryName name = RepositoryName.parse("new").get;
	BranchName branch = BranchName.parse("trunk").get;
	Description about = Description.parse("About").get;
	void fail(string) { throw new Exception("No"); }
	assertThrown(store.create(name, branch, about, &fail));
	assert(exists(buildPath(root, "new")) == false);
	bool prepared;
	void prepare(string full) { prepared = full == "new" && store.find("new").isNull; }
	Repository created = store.create(name, branch, about, &prepare).get;
	assert(prepared);
	assert(created.description() == "About");
	created.describe(Description.init);
	assert(created.description().length == 0);
	version (Posix)
	{
		import std.file : readText, remove, symlink;
		string target = buildPath(root, "target");
		write(target, "Linked\n");
		remove(buildPath(root, "new", "description"));
		symlink(target, buildPath(root, "new", "description"));
		created.describe(about);
		assert(created.description() == "About" && readText(target) == "Linked\n");
	}
	assert(created.headName() == "trunk");
	assert(created.refs().length == 0);
	assert(store.find("new").get == created);
	foreach (string taken; ["new", "plain", "Bare.git"])
		assert(store.create(RepositoryName.parse(taken).get, branch, about, &fail).isNull, taken);

	File temporary = store.temporaryFile();
	temporary.rawWrite("hello");
	temporary.rewind();
	assert(temporary.readln() == "hello");
	version (Posix)
		foreach (DirEntry entry; dirEntries(root, SpanMode.shallow))
			assert(baseName(entry.name)[0] != '.', entry.name);

	// Folders of accounts
	Account alice = Account(1, "alice");
	RepositoryStore owned = store.ownedBy(alice);
	assert(owned.list().length == 0 && owned.find("new").isNull);
	assert(owned.remove());
	void ignore(string full) { assert(full == "alice/new"); }
	assert(owned.create(name, branch, about, &ignore).get.name == "alice/new");
	assert(owned.find("new").get.name == "alice/new");
	assert(owned.list()[0].name == "alice/new");
	assert(store.find("alice").isNull);
	assert(owned.remove() == false);

	// Renaming
	string[] moves;
	void move(string from, string to) { moves ~= from ~ " " ~ to; }
	RepositoryName other = RepositoryName.parse("other").get;
	assert(owned.rename("new", name, &move).isNull);
	mkdirRecurse(buildPath(root, "alice", "other"));
	assert(owned.rename("new", other, &move).isNull);
	assert(moves.length == 0);
	rmdirRecurse(buildPath(root, "alice", "other"));
	assert(owned.rename("new", other, &move).get.name == "alice/other");
	assert(owned.find("new").isNull);
	assert(moves == ["alice/new alice/other"]);
	assertThrown(owned.rename("new", name, &move));
	assert(moves[1 .. $] == ["alice/new alice/new", "alice/new alice/new"]);

	// Copying
	Repository source = owned.find("other").get;
	RepositoryName copy = RepositoryName.parse("copy").get;
	assert(owned.reserve(other, &fail).isNull);
	assertThrown(owned.reserve(copy, &fail));
	string[] names;
	void remember(string full) { names ~= full; }
	PendingRepository pending = owned.reserve(copy, &remember).get;
	assert(owned.reserve(copy, &fail).isNull && owned.create(copy, branch, about, &fail).isNull);
	pending.copyFrom(source, about);
	assert(owned.find("copy").isNull);
	pending.publish();
	assert(owned.find("copy").get.headName() == "trunk" && owned.find("copy").get.description() == "About");
	rmdirRecurse(buildPath(root, "alice", "copy"));
	pending = owned.reserve(copy, &remember).get;
	Repository missing = Repository("missing", buildPath(root, "missing"));
	assertThrown(pending.copyFrom(missing, about));
	pending.cancel(&remember);
	assert(exists(buildPath(root, "alice", "copy")) == false);
	assert(names == ["alice/copy", "alice/copy", "alice/copy"]);
	pending = owned.reserve(copy, &remember).get;
	pending.copyFrom(source, about);
	write(store.temporaryPath(), "cut short");
	store.cleanUp();
	store.cleanUp();
	foreach (DirEntry entry; dirEntries(root, SpanMode.shallow))
		assert(baseName(entry.name)[0 .. 2] != ".u", entry.name);
	assert(exists(buildPath(root, "alice", "copy")) == false && exists(buildPath(root, UNFINISHED)) == false);
	assert(owned.list().length == 1);

	// Deleting, twice in the same second
	Repository repo = owned.find("other").get;
	string first = store.trash(repo);
	assert(exists(buildPath(first, "HEAD")));
	assert(owned.remove() && exists(buildPath(root, "alice")) == false);
	assertThrown(store.trash(repo));
	assert(owned.create(other, branch, about, (string) {}).isNull == false);
	string second = store.trash(repo);
	assert(second != first);
	assert(owned.remove() && store.find(TRASH).isNull);
	assert(store.list().length == 3);
	Trashed[] trashed = store.trashed();
	assert(trashed.length == 2 && owned.trashed().length == 0);
	foreach (Trashed old; trashed)
		old.remove();
	assert(exists(first) == false && exists(second) == false && store.trashed().length == 0);
}
unittest
{
	import std.datetime.date : DateTime;
	import std.datetime.timezone : UTC;
	foreach (string good; ["20261226T212200Z", "20261226T212200Z-2", "20261226T212200Z-13"])
		assert(Trashed.parse(buildPath("x", good)).get.time == SysTime(DateTime(2026, 12, 26, 21, 22), UTC()), good);
	foreach (string bad; ["", "x", "20261226", "20261226T212200", "20261226T212200Z-", "20261226T212200Z-old",
		"20261226T212200Z-2-3", "20261226T212200Z.bak", "20261226T212200+01:00", "20261226T212200-08",
		"20261226T212200.5Z", "20261326T212200Z", "2026-12-26T21:22:00Z", "-2", "é-2"])
		assert(Trashed.parse(buildPath("x", bad)).isNull, bad);
}
unittest
{
	foreach (string good; ["a", "dd-forge_2.git", "0"])
		assert(RepositoryName.parse(good).get.toString() == good);
	foreach (string bad; ["", ".", "..", ".git", "-a", "a.", "a/b", `a\b`, "a b", "a\n", "é", new string(101)])
		assert(RepositoryName.parse(bad).isNull, bad);
}
