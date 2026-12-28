/// Releases of repositories, made out of tags, and what is known about their files.
///
/// The files are in the folder of the repository, see Repository.releaseFiles, to go
/// wherever it goes.
module tharsis.releases;

import std.datetime.systime : Clock, SysTime;
import std.typecons : Nullable, nullable;
import d2sqlite3 : Database, Row;
import tharsis.accounts : AccountStore;
import tharsis.database : Storage;
import tharsis.pulls : Remark, Title;

/// Name of a file to download, which is also the end of its URL.
struct FileName
{
	/// Longest name, in bytes.
	enum size_t LENGTH_MAX = 200;

	private string name;

	/// Name from text, or null if it could be a path, or has something invisible in it.
	static Nullable!FileName parse(string text)
	{
		import std.algorithm.searching : canFind;
		import std.string : strip;
		import std.uni : isControl, isFormat;
		import std.utf : UTFException, validate;
		try
			validate(text);
		catch (UTFException)
			return Nullable!FileName();
		if (text.length == 0 || text.length > LENGTH_MAX || text == "." || text == ".." || text.strip != text)
			return Nullable!FileName();
		foreach (dchar c; text)
			if (isControl(c) || isFormat(c) || "/\\\u2028\u2029"d.canFind(c))
				return Nullable!FileName();
		return nullable(FileName(text));
	}

	///
	string toString() const { return name; }
}
unittest
{
	foreach (string good; ["tharsis_1.0~rc1+git-1_amd64.deb", "Café (1).zip", ".a", "a%2f", `"<b>"`])
		assert(FileName.parse(good).get.toString() == good);
	foreach (string bad; [null, ".", "..", "a/b", `a\b`, "a\n", "a\0", " a", "a ", "\xe9", "a\u202egpj.exe", "a\u2028b",
		new string(201)])
		assert(FileName.parse(bad).isNull, bad);
}

/// Release of a repository.
struct Release
{
	/// Unique among all repositories.
	long id;
	/// Unique in its repository.
	long number;
	/// Tag it is made out of, which can be gone.
	string tag;
	string title;
	/// Markdown, can be empty.
	string notes;
	/// Account that made it, or null once deleted.
	string author;
	SysTime created;
}

/// File of a release.
struct ReleaseFile
{
	string name;
	/// Name on the disk.
	string key;
	ulong size;
	/// Lowercase digits.
	string sha256;
}

/// Releases in the database. Safe to use from several threads.
final class ReleaseStore
{
	/// Keep releases in storage, next to accounts.
	this(Storage storage, AccountStore accounts)
	{
		this.storage = storage;
		this.accounts = accounts;
	}

	/// Add a release by an account. Its number, never given again, or 0 if the tag has one.
	long add(string repository, string tag, Title title, Remark notes, long author)
	{
		long number;
		storage.transact(()
		{
			if (byTag(repository, tag).isNull == false)
				return;
			long id = accounts.knownRepository(repository);
			database.execute("UPDATE repositories SET last_release = last_release + 1 WHERE id = ?", id);
			number = database.execute("SELECT last_release FROM repositories WHERE id = ?", id).oneValue!long;
			database.execute("INSERT INTO releases (repository, number, tag, title, notes, author, created) "~
				"VALUES (?, ?, ?, ?, ?, ?, ?)", id, number, tag, title.toString(), column(notes.toString()), author,
				Clock.currTime.toUnixTime);
		});
		return number;
	}

	/// Release of a repository, or null if there is none.
	Nullable!Release find(string repository, long number)
	{
		return first(select("WHERE repositories.name = ? AND number = ?", repository, number));
	}

	/// Release made out of a tag, or null if there is none.
	Nullable!Release byTag(string repository, string tag)
	{
		return first(select("WHERE repositories.name = ? AND tag = ?", repository, tag));
	}

	/// Releases of a repository, newest first.
	Release[] list(string repository, size_t count, size_t skip)
	{
		return select("WHERE repositories.name = ? ORDER BY number DESC LIMIT ? OFFSET ?", repository, count, skip);
	}

	/// Numbers of the releases of a repository, by tag.
	long[string] numbers(string repository)
	{
		long[string] numbers;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT tag, number FROM releases WHERE repository = "~
				"(SELECT id FROM repositories WHERE name = ?)", repository))
				numbers[row.peek!string(0)] = row.peek!long(1);
		return numbers;
	}

	/// Change the title and notes of a release.
	void edit(long id, Title title, Remark notes)
	{
		synchronized (storage)
			database.execute("UPDATE releases SET title = ?, notes = ? WHERE id = ?", title.toString(),
				column(notes.toString()), id);
	}

	/// Forget a release. The files it had.
	ReleaseFile[] remove(long id)
	{
		ReleaseFile[] had;
		storage.transact(()
		{
			had = files(id);
			database.execute("DELETE FROM releases WHERE id = ?", id);
		});
		return had;
	}

	/// Files of a release by name.
	ReleaseFile[] files(long id)
	{
		return selectFiles("WHERE release = ? ORDER BY name COLLATE NOCASE, name", id);
	}

	/// File of a release, or null if there is none.
	Nullable!ReleaseFile file(long id, string name)
	{
		ReleaseFile[] found = selectFiles("WHERE release = ? AND name = ?", id, name);
		return found.length ? nullable(found[0]) : Nullable!ReleaseFile();
	}

	/// Add all files to a release, or none if a name is taken, also by another of them.
	/// That name, or null.
	string addFiles(long id, const(ReleaseFile)[] added)
	{
		string taken;
		storage.transact(()
		{
			bool[string] names;
			foreach (ref const ReleaseFile file; files(id) ~ added)
			{
				if (file.name in names)
				{
					taken = file.name;
					return;
				}
				names[file.name] = true;
			}
			foreach (ref const ReleaseFile file; added)
				database.execute("INSERT INTO release_files (release, name, key, size, sha256) VALUES (?, ?, ?, ?, ?)",
					id, file.name, file.key, file.size, file.sha256);
		});
		return taken;
	}

	/// Forget a file of a release. False if there was none.
	bool removeFile(long id, ReleaseFile file)
	{
		synchronized (storage)
		{
			database.execute("DELETE FROM release_files WHERE release = ? AND key = ?", id, file.key);
			return database.changes != 0;
		}
	}

private:
	Storage storage;
	AccountStore accounts;

	/// Database, which has to be synchronized on.
	ref Database database() { return storage.database; }

	/// The first release, or null if there is none.
	static Nullable!Release first(Release[] found)
	{
		return found.length ? nullable(found[0]) : Nullable!Release();
	}

	/// Releases matching the end of a query.
	Release[] select(Args...)(string condition, Args args)
	{
		import std.datetime.timezone : UTC;
		Release[] releases;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT releases.id, number, tag, title, notes, accounts.name, "~
				"releases.created FROM releases JOIN repositories ON repositories.id = releases.repository "~
				"LEFT JOIN accounts ON accounts.id = releases.author " ~ condition, args))
				releases ~= Release(row.peek!long(0), row.peek!long(1), row.peek!string(2), row.peek!string(3),
					row.peek!string(4), row.peek!string(5), SysTime.fromUnixTime(row.peek!long(6), UTC()));
		return releases;
	}

	/// Files matching the end of a query.
	ReleaseFile[] selectFiles(Args...)(string condition, Args args)
	{
		ReleaseFile[] files;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT name, key, size, sha256 FROM release_files " ~ condition, args))
				files ~= ReleaseFile(row.peek!string(0), row.peek!string(1), row.peek!long(2), row.peek!string(3));
		return files;
	}
}

/// Text to keep in the database, where null strings become NULL.
private string column(string text)
{
	return text ? text : "";
}

unittest
{
	import std.exception : assertThrown;
	import tharsis.accounts : Account, AccountName;
	import tharsis.password : Password;

	Storage storage = new Storage(":memory:");
	scope(exit) storage.close();
	AccountStore accounts = new AccountStore(storage);
	Account alice = accounts.create(AccountName.parse("alice").get, Password.parse("password1").get, false).get;
	accounts.addRepository("alice/a", true);
	accounts.addRepository("alice/b", true);
	ReleaseStore releases = new ReleaseStore(storage, accounts);
	Title title = Title.parse("First").get;
	Remark notes = Remark.parse("*Hi*").get;

	assert(releases.add("alice/a", "v1", title, notes, alice.id) == 1);
	assert(releases.add("alice/a", "v1", title, notes, alice.id) == 0);
	assert(releases.add("alice/a", "x/v2", Title.parse("Second").get, Remark(), alice.id) == 2);
	assert(releases.add("alice/b", "v1", title, notes, alice.id) == 1);
	Release first = releases.find("alice/a", 1).get;
	assert(first.tag == "v1" && first.title == "First" && first.notes == "*Hi*" && first.author == "alice");
	assert(releases.byTag("alice/a", "x/v2").get.number == 2 && releases.byTag("alice/b", "x/v2").isNull);
	assert(releases.find("alice/a", 3).isNull && releases.find("alice/c", 1).isNull);
	assert(releases.list("alice/a", 10, 0).length == 2 && releases.list("alice/a", 10, 1) == [first]);
	assert(releases.numbers("alice/a") == ["v1": 1L, "x/v2": 2L]);
	releases.edit(first.id, Title.parse("New").get, Remark());
	assert(releases.find("alice/a", 1).get.title == "New" && releases.find("alice/a", 1).get.notes == "");

	// Files
	ReleaseFile one = ReleaseFile("one", "key1", 5L << 30, "ab");
	ReleaseFile two = ReleaseFile("Two", "key2", 0, "cd");
	assert(releases.addFiles(first.id, [two, one]) is null);
	assert(releases.files(first.id) == [one, two]);
	assert(releases.addFiles(first.id, [ReleaseFile("three", "key3"), ReleaseFile("one", "key4")]) == "one");
	assert(releases.addFiles(first.id, [ReleaseFile("three", "key3"), ReleaseFile("three", "key4")]) == "three");
	assert(releases.files(first.id).length == 2);
	assert(releases.file(first.id, "one").get == one && releases.file(first.id, "ONE").isNull);
	assert(releases.removeFile(first.id, two) && releases.removeFile(first.id, two) == false);

	// Numbers are not given again
	assert(releases.remove(first.id) == [one] && releases.files(first.id).length == 0);
	assertThrown(releases.addFiles(first.id, [one]));
	assert(releases.add("alice/a", "v1", title, notes, alice.id) == 3);
	accounts.renameRepository("alice/a", "alice/c");
	assert(releases.list("alice/c", 10, 0).length == 2 && releases.list("alice/a", 10, 0).length == 0);
	accounts.removeRepository("alice/c");
	assert(releases.list("alice/c", 10, 0).length == 0);
	accounts.remove(alice.id);
}
