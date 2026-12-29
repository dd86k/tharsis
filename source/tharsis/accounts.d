/// Accounts, their sessions, SSH keys, and access tokens, and what they can do with each repository.
module tharsis.accounts;

import core.time : minutes, MonoTime;
import std.conv : text;
import std.datetime.systime : Clock, SysTime;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;
import std.typecons : Nullable, nullable;
import d2sqlite3;
import tharsis.access_token : AccessToken, daysOf, TokenLife, TokenName;
import tharsis.database : Storage, toTime;
import tharsis.password;
import tharsis.ssh_key : SshKey;

/// Name to log in with, which also fits in URLs.
struct AccountName
{
	private string name;

	/// Name from text, or null if it has other than letters, digits, and inner "-_.".
	static Nullable!AccountName parse(string text)
	{
		import std.algorithm.searching : canFind;
		import std.ascii : isAlphaNum;
		if (text.length == 0 || text.length > 40 || isAlphaNum(text[0]) == false)
			return Nullable!AccountName();
		foreach (char c; text)
			if (isAlphaNum(c) == false && "-_.".canFind(c) == false)
				return Nullable!AccountName();
		return nullable(AccountName(text));
	}

	///
	string toString() const { return name; }
}

/// What someone can do with a repository. Each level includes those before.
enum Access { none, read, write }

/// Someone who can log in.
struct Account
{
	long id;
	string name;
	/// Can manage accounts and all repositories.
	bool admin;
	/// Cannot log in when false.
	bool active;
	SysTime created;

	/// True if the repository, like "alice/tools", is theirs.
	bool owns(string repository) const
	{
		import std.algorithm.searching : startsWith;
		return repository.startsWith(name ~ "/");
	}
}

/// SSH key of an account.
struct StoredKey
{
	/// Never used again for another key.
	long id;
	SshKey key;
	SysTime created;
}

/// Access token of an account, without its secret.
struct StoredToken
{
	/// Never used again for another token.
	long id;
	string name;
	/// Most it can do with any repository.
	Access most;
	SysTime created;
	/// Null if it never does.
	Nullable!SysTime expires;
	/// Null if it never was. Only right to the day.
	Nullable!SysTime used;

	/// True if it stopped working.
	bool expired() const
	{
		return expires.isNull == false && expires.get <= Clock.currTime;
	}
}

/// Thrown when logging in has to wait.
class TooManyAttempts : Exception
{
	///
	this(string file = __FILE__, size_t line = __LINE__)
	{
		super("Too many login attempts, try again in a minute", file, line);
	}
}

/// Seconds in a day.
private enum long DAY_SECONDS = 86_400;
/// How long a session lasts.
enum long SESSION_SECONDS = 30 * DAY_SECONDS;

/// Accounts in a SQLite database. Safe to use from several threads.
final class AccountStore
{
	/// Keep accounts in storage.
	this(Storage storage)
	{
		this.storage = storage;
		decoy = Password.parse(token()).get.hash();
	}

	/// Create an account, or null if the name is taken.
	Nullable!Account create(AccountName name, Password password, bool admin)
	{
		string hash = password.hash();
		synchronized (storage)
		{
			if (find(name).isNull == false)
				return Nullable!Account();
			database.execute("INSERT INTO accounts (name, password, admin, active, created) "~
				"VALUES (?, ?, ?, 1, ?)", name.toString(), hash, admin, Clock.currTime.toUnixTime);
			return find(name);
		}
	}

	/// Account called name in any case, or null if there is none.
	Nullable!Account find(AccountName name)
	{
		synchronized (storage)
		{
			Account[] found = select("WHERE name = ?", name.toString());
			return found.length ? nullable(found[0]) : Nullable!Account();
		}
	}

	/// All accounts by name.
	Account[] list()
	{
		synchronized (storage)
			return select("ORDER BY name");
	}

	/// True if someone can manage accounts.
	bool hasAdmin()
	{
		synchronized (storage)
			return select("WHERE admin AND active LIMIT 1").length != 0;
	}

	/// Change a password and end all sessions of the account.
	void setPassword(long id, Password password)
	{
		string hash = password.hash();
		synchronized (storage)
		{
			database.execute("UPDATE accounts SET password = ? WHERE id = ?", hash, id);
			database.execute("DELETE FROM sessions WHERE account = ?", id);
			failures.remove(id);
		}
	}

	/// Change what an account can do.
	void update(long id, bool admin, bool active)
	{
		synchronized (storage)
		{
			database.execute("UPDATE accounts SET admin = ?, active = ? WHERE id = ?", admin, active, id);
			if (active == false)
				database.execute("DELETE FROM sessions WHERE account = ?", id);
		}
	}

	/// Delete an account, along with its sessions, keys, and tokens, its access, and that of others to
	/// its repositories.
	void remove(long id)
	{
		storage.transact(()
		{
			string prefix = database.execute("SELECT name FROM accounts WHERE id = ?", id).oneValue!string ~ "/";
			database.execute("DELETE FROM repositories WHERE substr(name, 1, length(?1)) = ?1", prefix);
			database.execute("DELETE FROM accounts WHERE id = ?", id);
		});
	}

	/// Account with this name and password, or null if they are wrong.
	/// Throws TooManyAttempts after repeated failures.
	Nullable!Account authenticate(string name, string password)
	{
		import core.atomic : atomicOp;

		Nullable!AccountName parsed = AccountName.parse(name);
		Nullable!Account account;
		// Unknown names have to take as long as known ones
		string hash = decoy;
		string attempt = digest(text(processSecret, name.length, ":", name, password));
		synchronized (storage)
		{
			if (parsed.isNull == false)
				account = find(parsed.get);
			if (account.isNull == false)
			{
				hash = database.execute("SELECT password FROM accounts WHERE id = ?",
					account.get.id).oneValue!string;
				const(Verified) *known = attempt in verified;
				if (known && known.hash == hash && MonoTime.currTime < known.until && account.get.active)
					return account;
				const(Failures) *failed = account.get.id in failures;
				if (failed && failed.count >= FAILURES_MAX && MonoTime.currTime - failed.last < 1.minutes)
					throw new TooManyAttempts();
			}
		}

		// Hashing is slow on purpose, so it must not take every server thread
		scope(exit) atomicOp!"-="(hashing, 1);
		if (atomicOp!"+="(hashing, 1) > hashingMax())
			throw new TooManyAttempts();
		bool matches = password.length <= Password.LENGTH_MAX && verifyPassword(password, hash);
		if (account.isNull)
			return account;

		synchronized (storage)
		{
			if (matches && account.get.active)
			{
				failures.remove(account.get.id);
				remember(attempt, hash);
				return account;
			}
			Failures failed = failures.get(account.get.id, Failures());
			failures[account.get.id] = Failures(failed.count + 1, MonoTime.currTime);
			return Nullable!Account();
		}
	}

	/// Start a session. The secret to identify it.
	string startSession(long id)
	{
		string secret = token();
		long now = Clock.currTime.toUnixTime;
		synchronized (storage)
		{
			database.execute("DELETE FROM sessions WHERE expires <= ?", now);
			database.execute("INSERT INTO sessions (secret, account, expires) VALUES (?, ?, ?)",
				digest(secret), id, now + SESSION_SECONDS);
		}
		return secret;
	}

	/// Account of a session, or null if it ended.
	Nullable!Account session(string secret)
	{
		synchronized (storage)
		{
			Account[] found = select("WHERE active AND id = (SELECT account FROM sessions "~
				"WHERE secret = ? AND expires > ?)", digest(secret), Clock.currTime.toUnixTime);
			return found.length ? nullable(found[0]) : Nullable!Account();
		}
	}

	/// End a session.
	void endSession(string secret)
	{
		synchronized (storage)
			database.execute("DELETE FROM sessions WHERE secret = ?", digest(secret));
	}

	/// Let an account log in using key. False if it, or another account, has it already.
	bool addKey(long id, SshKey key)
	{
		synchronized (storage)
		{
			database.execute("INSERT INTO ssh_keys (account, blob, comment, created) VALUES (?, ?, ?, ?) "~
				"ON CONFLICT DO NOTHING", id, key.base64, key.comment, Clock.currTime.toUnixTime);
			return database.changes != 0;
		}
	}

	/// Remove a key of an account. False if it has no such one.
	bool removeKey(long id, long key)
	{
		synchronized (storage)
		{
			database.execute("DELETE FROM ssh_keys WHERE id = ? AND account = ?", key, id);
			return database.changes != 0;
		}
	}

	/// Keys of an account, oldest first.
	StoredKey[] keys(long id)
	{
		import std.datetime.timezone : UTC;
		StoredKey[] keys;
		synchronized (storage)
			foreach (Row row; database.execute(
				"SELECT id, blob, comment, created FROM ssh_keys WHERE account = ? ORDER BY id", id))
			{
				SshKey key = SshKey.parseBlob(row.peek!string(1)).get;
				key.comment = row.peek!string(2);
				keys ~= StoredKey(row.peek!long(0), key, SysTime.fromUnixTime(row.peek!long(3), UTC()));
			}
		return keys;
	}

	/// ID of a key that someone can log in with, or null if there is none.
	Nullable!long findKey(SshKey key)
	{
		synchronized (storage)
		{
			foreach (Row row; database.execute("SELECT ssh_keys.id FROM ssh_keys "~
				"JOIN accounts ON accounts.id = account WHERE active AND blob = ?", key.base64))
				return nullable(row.peek!long(0));
			return Nullable!long();
		}
	}

	/// Account that can log in with the key of this ID, or null if there is none.
	Nullable!Account keyOwner(long key)
	{
		synchronized (storage)
		{
			Account[] found = select("WHERE active AND id = (SELECT account FROM ssh_keys WHERE id = ?)", key);
			return found.length ? nullable(found[0]) : Nullable!Account();
		}
	}

	/// Create an access token for an account, which can do up to most. Only its digest is kept.
	AccessToken addToken(long id, TokenName name, Access most, TokenLife life)
	{
		AccessToken created = AccessToken.create();
		long now = Clock.currTime.toUnixTime;
		Nullable!long expires;
		if (life != TokenLife.forever)
			expires = now + daysOf(life) * DAY_SECONDS;
		synchronized (storage)
			database.execute("INSERT INTO access_tokens (account, secret, name, can_write, created, expires) "~
				"VALUES (?, ?, ?, ?, ?, ?)", id, digest(created.toString()), name.toString(),
				most == Access.write, now, expires);
		return created;
	}

	/// Remove an access token of an account. False if it has no such one.
	bool removeToken(long id, long token)
	{
		synchronized (storage)
		{
			database.execute("DELETE FROM access_tokens WHERE id = ? AND account = ?", token, id);
			return database.changes != 0;
		}
	}

	/// Access tokens of an account, oldest first, with those that expired.
	StoredToken[] tokens(long id)
	{
		Nullable!SysTime optional(Nullable!long seconds)
		{
			return seconds.isNull ? Nullable!SysTime() : nullable(toTime(seconds.get));
		}
		StoredToken[] tokens;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT id, name, can_write, created, expires, last_used "~
				"FROM access_tokens WHERE account = ? ORDER BY id", id))
				tokens ~= StoredToken(row.peek!long(0), row.peek!string(1),
					row.peek!bool(2) ? Access.write : Access.read, toTime(row.peek!long(3)),
					optional(row.peek!(Nullable!long)(4)), optional(row.peek!(Nullable!long)(5)));
		return tokens;
	}

	/// Account with this name and access token, or null if they are wrong. Also gets the
	/// most that the token can do with any repository.
	Nullable!Account authenticate(string name, AccessToken token, out Access most)
	{
		long now = Clock.currTime.toUnixTime;
		synchronized (storage)
		{
			long id, owner;
			Nullable!long used;
			foreach (Row row; database.execute("SELECT id, account, can_write, last_used FROM access_tokens "~
				"WHERE secret = ? AND (expires IS NULL OR expires > ?)", digest(token.toString()), now))
			{
				id = row.peek!long(0);
				owner = row.peek!long(1);
				most = row.peek!bool(2) ? Access.write : Access.read;
				used = row.peek!(Nullable!long)(3);
			}
			Account[] found = select("WHERE active AND id = ? AND name = ?", owner, name);
			if (found.length == 0)
			{
				most = Access.none;
				return Nullable!Account();
			}
			// Git asks several times for each command, so do not write on all of them
			if (used.isNull || used.get / DAY_SECONDS != now / DAY_SECONDS)
				database.execute("UPDATE access_tokens SET last_used = ? WHERE id = ?", now, id);
			return nullable(found[0]);
		}
	}

	/// True if anyone can read the repository. They are private until told otherwise.
	bool isPublic(string repository)
	{
		synchronized (storage)
			return database.execute("SELECT count(*) FROM repositories WHERE name = ? AND public",
				repository).oneValue!long != 0;
	}

	/// What each account can do with a repository, by account ID. Has only those given access.
	Access[long] members(string repository)
	{
		Access[long] members;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT account, can_write FROM members "~
				"WHERE repository = (SELECT id FROM repositories WHERE name = ?)", repository))
				members[row.peek!long(0)] = row.peek!bool(1) ? Access.write : Access.read;
		return members;
	}

	/// Names of the repositories of others that an account was given access to, sorted.
	string[] memberships(ref const Account account)
	{
		string[] names;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT name FROM repositories JOIN members "~
				"ON members.repository = repositories.id WHERE account = ? ORDER BY name COLLATE NOCASE", account.id))
				if (account.owns(row.peek!string(0)) == false)
					names ~= row.peek!string(0);
		return names;
	}

	/// Set who can use a repository, besides its owner and admins.
	void setAccess(string repository, bool everyone, Access[long] members)
	{
		storage.transact(()
		{
			long id = knownRepository(repository);
			database.execute("UPDATE repositories SET public = ? WHERE id = ?", everyone, id);
			database.execute("DELETE FROM members WHERE repository = ?", id);
			foreach (long account, Access access; members)
				if (access != Access.none)
					database.execute("INSERT INTO members (repository, account, can_write) VALUES (?, ?, ?)",
						id, account, access == Access.write);
		});
	}

	/// Start with a new repository, copied from origin unless null, and then without
	/// issues. Drops what is left of an earlier one of this name.
	void addRepository(string repository, bool everyone, string origin = null)
	{
		storage.transact(()
		{
			database.execute("DELETE FROM repositories WHERE name = ?", repository);
			long id = knownRepository(repository);
			database.execute("UPDATE repositories SET public = ? WHERE id = ?", everyone, id);
			if (origin)
				database.execute("UPDATE repositories SET origin = ?, has_issues = 0 WHERE id = ?",
					knownRepository(origin), id);
		});
	}

	/// Drop what is known about a repository, including its issues and pull requests.
	void removeRepository(string repository)
	{
		synchronized (storage)
			database.execute("DELETE FROM repositories WHERE name = ?", repository);
	}

	/// Take what is known about a repository to its new name.
	void renameRepository(string from, string to)
	{
		storage.transact(()
		{
			database.execute("DELETE FROM repositories WHERE name = ?", to);
			database.execute("UPDATE repositories SET name = ? WHERE name = ?", to, from);
		});
	}

	/// ID of a repository, for the other tables. Starts to know it if needed.
	package long knownRepository(string repository)
	{
		synchronized (storage)
		{
			database.execute("INSERT INTO repositories (name) VALUES (?) ON CONFLICT DO NOTHING", repository);
			return database.execute("SELECT id FROM repositories WHERE name = ?", repository).oneValue!long;
		}
	}

	/// True if a repository keeps track of issues. They do until told otherwise.
	bool hasIssues(string repository)
	{
		synchronized (storage)
			return database.execute("SELECT count(*) FROM repositories WHERE name = ? AND NOT has_issues",
				repository).oneValue!long == 0;
	}

	/// Set if a repository keeps track of issues. Those it has stay in the database.
	void setIssues(string repository, bool enabled)
	{
		storage.transact(()
		{
			database.execute("UPDATE repositories SET has_issues = ? WHERE id = ?", enabled,
				knownRepository(repository));
		});
	}

	/// Name of the repository that this one was copied from, or null.
	string origin(string repository)
	{
		synchronized (storage)
		{
			foreach (Row row; database.execute("SELECT origins.name FROM repositories "~
				"JOIN repositories origins ON origins.id = repositories.origin "~
				"WHERE repositories.name = ?", repository))
				return row.peek!string(0);
			return null;
		}
	}

	/// Names of the direct copies of a repository, sorted.
	string[] forks(string repository)
	{
		string[] names;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT name FROM repositories WHERE origin = "~
				"(SELECT id FROM repositories WHERE name = ?) ORDER BY name COLLATE NOCASE", repository))
				names ~= row.peek!string(0);
		return names;
	}

	/// What an account can do with a repository, or a visitor when null.
	Access access(Nullable!Account account, string repository)
	{
		if (account.isNull == false)
		{
			if (account.get.admin || account.get.owns(repository))
				return Access.write;
			if (Access *given = account.get.id in members(repository))
				return *given;
		}
		return isPublic(repository) ? Access.read : Access.none;
	}

private:
	/// Failed logins in a row before they are slowed down
	enum FAILURES_MAX = 10;

	/// Failed logins in a row
	static struct Failures
	{
		uint count;
		MonoTime last;
	}

	/// Login that was right, as git repeats its own on every request
	static struct Verified
	{
		/// Stored hash it was right for
		string hash;
		MonoTime until;
	}

	Storage storage;
	/// Hash to check when an account does not exist
	string decoy;
	/// Failed logins by account ID
	Failures[long] failures;
	/// Recent logins by a digest of name and password
	Verified[string] verified;
	/// Passwords being hashed
	shared int hashing;

	/// Database, which has to be synchronized on.
	ref Database database() { return storage.database; }

	/// Accounts matching the end of a query.
	Account[] select(Args...)(string condition, Args args)
	{
		import std.datetime.timezone : UTC;
		Account[] accounts;
		foreach (Row row; database.execute(
			"SELECT id, name, admin, active, created FROM accounts " ~ condition, args))
			accounts ~= Account(row.peek!long(0), row.peek!string(1), row.peek!bool(2),
				row.peek!bool(3), SysTime.fromUnixTime(row.peek!long(4), UTC()));
		return accounts;
	}

	/// Skip hashing for a login over the next minutes.
	void remember(string attempt, string hash)
	{
		MonoTime now = MonoTime.currTime;
		foreach (string key; verified.keys)
			if (verified[key].until <= now)
				verified.remove(key);
		verified[attempt] = Verified(hash, now + 5.minutes);
	}
}

private:

/// Keeps digests of passwords useless outside of this process.
immutable string processSecret;

shared static this()
{
	processSecret = token();
}

/// Most passwords hashed at once.
int hashingMax()
{
	import std.algorithm.comparison : clamp;
	import std.parallelism : totalCPUs;
	return clamp(cast(int)totalCPUs / 2, 1, 4);
}

/// Random text nobody can guess.
string token()
{
	return randomBytes!32.toHexString!(LetterCase.lower).idup;
}

/// SHA-256 of a secret, enough for random ones.
string digest(string secret)
{
	return sha256Of(secret).toHexString!(LetterCase.lower).idup;
}

unittest
{
	assert(AccountName.parse("dd86k").isNull == false);
	foreach (string bad; ["", "-a", ".", "a b", "a/b", "é", "a\n", "a:b", new string(41)])
		assert(AccountName.parse(bad).isNull, bad);
}
unittest
{
	import std.exception : assertThrown;

	Storage storage = new Storage(":memory:");
	scope(exit) storage.close();
	AccountStore store = new AccountStore(storage);
	AccountName name = AccountName.parse("Alice").get;
	Password password = Password.parse("password1").get;
	assert(store.hasAdmin == false);
	Account alice = store.create(name, password, false).get;
	assert(store.create(AccountName.parse("alice").get, password, false).isNull);
	assert(alice.active && alice.admin == false);

	// Logins and sessions
	assert(store.authenticate("alice", "password1").get.id == alice.id);
	assert(store.authenticate("alice", "password2").isNull);
	assert(store.authenticate("bob", "password1").isNull);
	string secret = store.startSession(alice.id);
	assert(store.session(secret).get.name == "Alice");
	assert(store.session(digest(secret)).isNull);
	store.endSession(secret);
	assert(store.session(secret).isNull);
	secret = store.startSession(alice.id);
	store.setPassword(alice.id, Password.parse("password3").get);
	assert(store.session(secret).isNull);
	assert(store.authenticate("alice", "password1").isNull);
	secret = store.startSession(alice.id);
	store.update(alice.id, false, false);
	assert(store.session(secret).isNull);
	assert(store.authenticate("alice", "password3").isNull);
	store.update(alice.id, false, true);

	// Access
	Nullable!Account visitor;
	assert(store.access(visitor, "repo") == Access.none);
	assert(store.access(nullable(alice), "repo") == Access.none);
	store.setAccess("repo", false, [alice.id: Access.read]);
	assert(store.access(visitor, "repo") == Access.none);
	assert(store.access(nullable(alice), "repo") == Access.read);
	assert(store.access(nullable(alice), "Repo") == Access.none);
	store.setAccess("repo", true, [alice.id: Access.write]);
	assert(store.access(visitor, "repo") == Access.read);
	assert(store.access(nullable(alice), "repo") == Access.write);
	store.setAccess("repo", true, [alice.id: Access.none]);
	assert(store.access(nullable(alice), "repo") == Access.read);
	assert(store.members("repo").length == 0);
	store.update(alice.id, true, true);
	assert(store.hasAdmin);
	assert(store.access(store.find(name), "other") == Access.write);

	// Guessing
	store.setPassword(alice.id, password);
	assert(store.authenticate("alice", "password1").isNull == false);
	foreach (size_t i; 0 .. AccountStore.FAILURES_MAX)
		assert(store.authenticate("alice", "wrong").isNull);
	assertThrown!TooManyAttempts(store.authenticate("alice", "wrong"));
	assert(store.authenticate("alice", "password1").isNull == false); // Remembered

	// Owners
	store.update(alice.id, false, true);
	alice = store.find(name).get;
	Account bob = store.create(AccountName.parse("bob").get, password, false).get;
	assert(alice.owns("Alice/repo"));
	foreach (string other; ["bob/repo", "Alice", "Alice2/repo", "repo"])
		assert(alice.owns(other) == false, other);
	assert(store.access(nullable(alice), "Alice/repo") == Access.write);
	assert(store.access(nullable(bob), "Alice/repo") == Access.none);

	// Keys
	enum KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl home";
	SshKey key = SshKey.parse(KEY).get;
	assert(store.findKey(key).isNull && store.addKey(alice.id, key));
	assert(store.addKey(alice.id, key) == false && store.addKey(bob.id, key) == false);
	long keyId = store.findKey(key).get;
	assert(store.keyOwner(keyId).get.id == alice.id && store.keyOwner(keyId + 1).isNull);
	assert(store.keys(alice.id)[0].key == key && store.keys(bob.id).length == 0);
	store.update(alice.id, false, false);
	assert(store.findKey(key).isNull && store.keyOwner(keyId).isNull);
	store.update(alice.id, false, true);
	assert(store.removeKey(bob.id, keyId) == false && store.removeKey(alice.id, keyId));
	assert(store.findKey(key).isNull && store.keyOwner(keyId).isNull);
	assert(store.addKey(alice.id, key) && store.findKey(key).get > keyId);

	// Access tokens
	Access most;
	AccessToken token = store.addToken(alice.id, TokenName.parse("CI").get, Access.write, TokenLife.month);
	assert(store.tokens(alice.id)[0].used.isNull && store.tokens(bob.id).length == 0);
	assert(store.authenticate("bob", token, most).isNull && most == Access.none);
	assert(store.authenticate("alice", AccessToken.create(), most).isNull && most == Access.none);
	assert(store.tokens(alice.id)[0].used.isNull);
	assert(store.authenticate("ALICE", token, most).get.id == alice.id && most == Access.write);
	StoredToken stored = store.tokens(alice.id)[0];
	assert(stored.name == "CI" && stored.most == Access.write && stored.used.isNull == false);
	assert((stored.expires.get - stored.created).total!"days" == 30 && stored.expired == false);
	store.setPassword(alice.id, password);
	assert(store.authenticate("alice", token.toString()).isNull);
	assert(store.authenticate("alice", token, most).isNull == false);
	store.update(alice.id, false, false);
	assert(store.authenticate("alice", token, most).isNull);
	store.update(alice.id, false, true);
	storage.database.run("UPDATE access_tokens SET last_used = 1");
	assert(store.authenticate("alice", token, most).isNull == false);
	assert(store.tokens(alice.id)[0].used.get > toTime(1));
	storage.database.run("UPDATE access_tokens SET expires = created");
	assert(store.authenticate("alice", token, most).isNull && store.tokens(alice.id)[0].expired);
	assert(store.removeToken(bob.id, stored.id) == false && store.removeToken(alice.id, stored.id));
	assert(store.tokens(alice.id).length == 0);
	token = store.addToken(alice.id, TokenName.parse("Reader").get, Access.read, TokenLife.forever);
	assert(store.authenticate("alice", token, most).isNull == false && most == Access.read);
	stored = store.tokens(alice.id)[0];
	assert(stored.expires.isNull && stored.expired == false);

	store.setAccess("bob/repo", false, [alice.id: Access.read]);
	store.setAccess("Alice/repo", true, [bob.id: Access.write]);
	store.setAccess("Alice2/repo", true, [bob.id: Access.write]);
	assert(store.memberships(bob) == ["Alice/repo", "Alice2/repo"] && store.memberships(alice) == ["bob/repo"]);
	store.setAccess("bob/own", false, [bob.id: Access.read]);
	assert(store.memberships(bob).length == 2);
	store.removeRepository("bob/own");

	// Renamed repositories
	store.setAccess("bob/new", true, [alice.id: Access.write]);
	store.renameRepository("bob/repo", "bob/new");
	assert(store.members("bob/new") == [alice.id: Access.read] && store.isPublic("bob/new") == false);
	assert(store.members("bob/repo").length == 0);
	store.renameRepository("bob/new", "bob/repo");
	assert(store.members("bob/repo") == [alice.id: Access.read]);

	// Forks
	store.addRepository("bob/b", true, "Alice/repo");
	store.addRepository("bob/A", false, "Alice/repo");
	assert(store.hasIssues("Alice/repo") && store.hasIssues("bob/A") == false && store.hasIssues("unknown"));
	store.setIssues("bob/A", true);
	store.setIssues("unknown", false);
	assert(store.hasIssues("bob/A") && store.hasIssues("unknown") == false);
	store.addRepository("Alice/again", false, "bob/b");
	assert(store.isPublic("bob/b") && store.isPublic("bob/A") == false);
	assert(store.forks("Alice/repo") == ["bob/A", "bob/b"]);
	assert(store.origin("bob/A") == "Alice/repo" && store.origin("Alice/repo") is null);
	store.renameRepository("bob/b", "bob/c");
	assert(store.origin("bob/c") == "Alice/repo" && store.origin("Alice/again") == "bob/c");
	store.removeRepository("bob/c");
	assert(store.origin("Alice/again") is null && store.origin("bob/c") is null);
	assert(store.isPublic("bob/c") == false);
	store.addRepository("bob/A", false);
	assert(store.origin("bob/A") is null);
	store.addRepository("bob/A", false, "Alice/repo");
	store.addRepository("Alice/again", false, "bob/A");

	store.remove(alice.id);
	assert(store.findKey(key).isNull);
	assert(store.authenticate("alice", token, most).isNull && store.tokens(alice.id).length == 0);
	assert(store.find(name).isNull);
	assert(store.members("bob/repo").length == 0);
	assert(store.members("Alice/repo").length == 0 && store.isPublic("Alice/repo") == false);
	assert(store.origin("bob/A") is null && store.origin("Alice/again") is null);
	assert(store.members("Alice2/repo").length == 1 && store.isPublic("Alice2/repo"));
}
