/// SQLite database holding everything besides the repositories themselves.
module tharsis.database;

import std.conv : text;
import std.datetime.systime : SysTime;
import d2sqlite3 : Database;

/// Database shared by the stores. Has to be synchronized on to use it.
final class Storage
{
	/// Open the database at path, created if missing.
	this(string path)
	{
		// Has password hashes. SQLite gives its journal the same permissions
		version (Posix)
		{
			import std.conv : octal;
			import std.file : exists, setAttributes;
			import std.stdio : File;
			if (path != ":memory:" && exists(path) == false)
			{
				File(path, "w").close();
				setAttributes(path, octal!600);
			}
		}
		database = Database(path);
		// The command line can change accounts of a running server
		database.run("PRAGMA busy_timeout = 5000");
		database.run("PRAGMA foreign_keys = ON");
		migrate(path);
	}

	/// For whoever is synchronized on this.
	Database database;

	/// Do all of work, or nothing if it throws.
	void transact(scope void delegate() work)
	{
		synchronized (this)
		{
			database.begin();
			scope(failure) database.rollback();
			work();
			database.commit();
		}
	}

	/// Close the database. Nothing else can be called after.
	void close()
	{
		synchronized (this)
			database.close();
	}

private:
	/// Versions from before the first schema here, which cannot be used
	enum ABANDONED = 5;
	/// Steps to the current schema. The database remembers how many it went through.
	///
	/// Repositories are those that something is known about. The folders decide which
	/// ones exist.
	static immutable string[] MIGRATIONS = [
		`CREATE TABLE accounts (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			name TEXT NOT NULL UNIQUE COLLATE NOCASE,
			password TEXT NOT NULL,
			admin INTEGER NOT NULL,
			active INTEGER NOT NULL,
			created INTEGER NOT NULL
		);
		CREATE TABLE sessions (
			secret TEXT PRIMARY KEY,
			account INTEGER NOT NULL REFERENCES accounts ON DELETE CASCADE,
			expires INTEGER NOT NULL
		);
		CREATE INDEX sessions_by_account ON sessions (account);
		CREATE TABLE ssh_keys (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			account INTEGER NOT NULL REFERENCES accounts ON DELETE CASCADE,
			blob TEXT NOT NULL UNIQUE,
			comment TEXT NOT NULL,
			created INTEGER NOT NULL
		);
		CREATE INDEX ssh_keys_by_account ON ssh_keys (account);
		CREATE TABLE repositories (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			name TEXT NOT NULL UNIQUE,
			public INTEGER NOT NULL DEFAULT 0,
			origin INTEGER REFERENCES repositories ON DELETE SET NULL,
			last_pull INTEGER NOT NULL DEFAULT 0
		);
		CREATE INDEX repositories_by_origin ON repositories (origin);
		CREATE TABLE members (
			repository INTEGER NOT NULL REFERENCES repositories ON DELETE CASCADE,
			account INTEGER NOT NULL REFERENCES accounts ON DELETE CASCADE,
			can_write INTEGER NOT NULL,
			PRIMARY KEY (repository, account)
		);
		CREATE INDEX members_by_account ON members (account);
		CREATE TABLE pulls (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			repository INTEGER NOT NULL REFERENCES repositories ON DELETE CASCADE,
			number INTEGER NOT NULL,
			author INTEGER REFERENCES accounts ON DELETE SET NULL,
			created INTEGER NOT NULL,
			state TEXT NOT NULL,
			title TEXT NOT NULL,
			description TEXT NOT NULL,
			source INTEGER REFERENCES repositories ON DELETE SET NULL,
			source_branch TEXT NOT NULL,
			branch TEXT NOT NULL,
			base TEXT NOT NULL,
			head TEXT NOT NULL,
			UNIQUE (repository, number)
		);
		CREATE INDEX pulls_by_source ON pulls (source);
		CREATE INDEX pulls_by_author ON pulls (author);
		CREATE TABLE pull_threads (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			pull INTEGER NOT NULL REFERENCES pulls ON DELETE CASCADE,
			side TEXT NOT NULL,
			revision TEXT NOT NULL,
			path TEXT NOT NULL,
			line INTEGER NOT NULL,
			excerpt TEXT NOT NULL
		);
		CREATE INDEX pull_threads_by_pull ON pull_threads (pull);
		CREATE TABLE pull_events (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			pull INTEGER NOT NULL REFERENCES pulls ON DELETE CASCADE,
			author INTEGER REFERENCES accounts ON DELETE SET NULL,
			created INTEGER NOT NULL,
			kind TEXT NOT NULL,
			body TEXT NOT NULL,
			revision TEXT,
			thread INTEGER REFERENCES pull_threads ON DELETE CASCADE
		);
		CREATE INDEX pull_events_by_pull ON pull_events (pull);
		CREATE INDEX pull_events_by_thread ON pull_events (thread);
		CREATE INDEX pull_events_by_author ON pull_events (author);`,
		// Branches without a rule are protected only while they are the default
		`CREATE TABLE branch_rules (
			repository INTEGER NOT NULL REFERENCES repositories ON DELETE CASCADE,
			branch TEXT NOT NULL,
			protected INTEGER NOT NULL,
			PRIMARY KEY (repository, branch)
		);`,
		`ALTER TABLE repositories ADD COLUMN last_release INTEGER NOT NULL DEFAULT 0;
		CREATE TABLE releases (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			repository INTEGER NOT NULL REFERENCES repositories ON DELETE CASCADE,
			number INTEGER NOT NULL,
			tag TEXT NOT NULL,
			title TEXT NOT NULL,
			notes TEXT NOT NULL,
			author INTEGER REFERENCES accounts ON DELETE SET NULL,
			created INTEGER NOT NULL,
			UNIQUE (repository, number),
			UNIQUE (repository, tag)
		);
		CREATE INDEX releases_by_author ON releases (author);
		CREATE TABLE release_files (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			release INTEGER NOT NULL REFERENCES releases ON DELETE CASCADE,
			name TEXT NOT NULL,
			key TEXT NOT NULL UNIQUE,
			size INTEGER NOT NULL,
			sha256 TEXT NOT NULL,
			UNIQUE (release, name)
		);`,
		// Forks start without issues, as those belong with the original
		`ALTER TABLE repositories ADD COLUMN last_issue INTEGER NOT NULL DEFAULT 0;
		ALTER TABLE repositories ADD COLUMN has_issues INTEGER NOT NULL DEFAULT 1;
		UPDATE repositories SET has_issues = 0 WHERE origin IS NOT NULL;
		CREATE TABLE issues (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			repository INTEGER NOT NULL REFERENCES repositories ON DELETE CASCADE,
			number INTEGER NOT NULL,
			author INTEGER REFERENCES accounts ON DELETE SET NULL,
			created INTEGER NOT NULL,
			state TEXT NOT NULL,
			title TEXT NOT NULL,
			description TEXT NOT NULL,
			UNIQUE (repository, number)
		);
		CREATE INDEX issues_by_author ON issues (author);
		CREATE TABLE issue_events (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			issue INTEGER NOT NULL REFERENCES issues ON DELETE CASCADE,
			author INTEGER REFERENCES accounts ON DELETE SET NULL,
			created INTEGER NOT NULL,
			kind TEXT NOT NULL,
			body TEXT NOT NULL
		);
		CREATE INDEX issue_events_by_issue ON issue_events (issue);
		CREATE INDEX issue_events_by_author ON issue_events (author);`,
		// Without a time in expires, they never do
		`CREATE TABLE access_tokens (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			account INTEGER NOT NULL REFERENCES accounts ON DELETE CASCADE,
			secret TEXT NOT NULL UNIQUE,
			name TEXT NOT NULL,
			can_write INTEGER NOT NULL,
			created INTEGER NOT NULL,
			expires INTEGER,
			last_used INTEGER
		);
		CREATE INDEX access_tokens_by_account ON access_tokens (account);`,
	];

	/// Bring the database at path to the current schema.
	void migrate(string path)
	{
		// Takes the write lock first, another process can be doing the same
		database.run("BEGIN IMMEDIATE");
		scope(failure) database.rollback();
		long done = database.execute("PRAGMA user_version").oneValue!long;
		if (done > 0 && done <= ABANDONED)
			throw new Exception(text(path, " is from a too old version of Tharsis, delete it to start over"));
		if (done)
			done -= ABANDONED;
		if (done < 0 || done > MIGRATIONS.length)
			throw new Exception(text(path, " is from a newer version of Tharsis"));
		foreach (string step; MIGRATIONS[cast(size_t)done .. $])
			database.run(step);
		database.run(text("PRAGMA user_version = ", ABANDONED + MIGRATIONS.length));
		database.commit();
	}
}

/// Text to keep in the database, where null strings become NULL.
package string column(string text)
{
	return text ? text : "";
}

/// Time from the database.
package SysTime toTime(long seconds)
{
	import std.datetime.timezone : UTC;
	return SysTime.fromUnixTime(seconds, UTC());
}

unittest
{
	import std.exception : assertThrown;
	import std.file : exists, remove, tempDir;
	import std.path : buildPath;
	import std.process : thisProcessID;

	string path = buildPath(tempDir, text("tharsis-database-", thisProcessID, ".db"));
	scope(exit)
		if (exists(path))
			remove(path);

	long count(Storage storage)
	{
		return storage.database.execute("SELECT count(*) FROM repositories").oneValue!long;
	}
	Storage storage = new Storage(path);
	storage.transact(() { storage.database.run("INSERT INTO repositories (name) VALUES ('a')"); });
	assertThrown(storage.transact(()
	{
		storage.database.run("INSERT INTO repositories (name) VALUES ('b')");
		throw new Exception("No");
	}));
	storage.close();
	storage = new Storage(path);
	assert(count(storage) == 1);
	storage.close();

	// From the first schema
	Database old = Database(path);
	old.run("DROP TABLE branch_rules; DROP TABLE release_files; DROP TABLE releases; "~
		"DROP TABLE access_tokens; DROP TABLE issue_events; DROP TABLE issues; ALTER TABLE repositories DROP COLUMN last_release; "~
		"ALTER TABLE repositories DROP COLUMN last_issue; ALTER TABLE repositories DROP COLUMN has_issues; "~
		"INSERT INTO repositories (name, origin) VALUES ('fork', 1); PRAGMA user_version = 6");
	old.close();
	storage = new Storage(path);
	assert(count(storage) == 2);
	assert(storage.database.execute("SELECT name FROM repositories WHERE has_issues").oneValue!string == "a");
	storage.database.run("INSERT INTO branch_rules VALUES (1, 'main', 1)");
	storage.close();

	foreach (string wrong; ["1", "5", "1000", "-1"])
	{
		Database other = Database(path);
		other.run("PRAGMA user_version = " ~ wrong);
		other.close();
		assertThrown(new Storage(path), wrong);
	}
}
