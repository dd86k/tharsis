/// Protected branches, which pushes cannot delete or rewrite.
///
/// Git only runs hooks for this, so there is one in the data folder. The default branch
/// is protected unless someone stopped that.
/// NOTE: Where files ignore case, a push to "MAIN" gets around it for "main".
module tharsis.protection;

import d2sqlite3 : Database, Row;
import tharsis.accounts : AccountStore;
import tharsis.database : Storage;
import tharsis.git : Guard, Repository;

/// Folder of the hook, in the folder called data. Absolute, as git runs elsewhere.
string hooksPath(string data)
{
	import std.path : absolutePath, buildNormalizedPath;
	return buildNormalizedPath(absolutePath(data), "hooks");
}

/// Knows the protected branches of all repositories.
final class Protections
{
	/// Keep them in storage, and write the hook to the folder called data. Throws if
	/// programs cannot run there.
	this(Storage storage, AccountStore accounts, string data)
	{
		this.storage = storage;
		this.accounts = accounts;
		hooks = hooksPath(data);
		writeHook(hooks);
		Guard.of(hooks, null).enforceHook();
	}

	/// What a push to repo has to leave alone.
	Guard guard(ref const Repository repo)
	{
		return Guard.of(hooks, list(repo));
	}

	/// Names of the protected branches of repo, sorted. Can have some that are gone.
	string[] list(ref const Repository repo)
	{
		return list(repo.name, repo.currentBranch());
	}

	/// Protect a branch of a repository, or stop that.
	void set(string repository, string branch, bool on)
	{
		storage.transact(()
		{
			database.execute("INSERT OR REPLACE INTO branch_rules (repository, branch, protected) VALUES (?, ?, ?)",
				accounts.knownRepository(repository), branch, on);
		});
	}

	/// Follow a branch of a repository to its new name.
	void rename(string repository, string from, string to)
	{
		storage.transact(()
		{
			long id = accounts.knownRepository(repository);
			database.execute("DELETE FROM branch_rules WHERE repository = ? AND branch = ?", id, to);
			database.execute("UPDATE branch_rules SET branch = ? WHERE repository = ? AND branch = ?", to, id, from);
		});
	}

	/// Forget a branch that was deleted.
	void forget(string repository, string branch)
	{
		synchronized (storage)
			database.execute("DELETE FROM branch_rules WHERE branch = ? AND "~
				"repository = (SELECT id FROM repositories WHERE name = ?)", branch, repository);
	}

private:
	Storage storage;
	AccountStore accounts;
	/// Folder of the hook
	string hooks;

	/// Database, which has to be synchronized on.
	ref Database database() { return storage.database; }

	/// Protected branches of a repository with head as the default one, or null for none.
	string[] list(string repository, string head)
	{
		import std.algorithm.sorting : sort;
		string[] names;
		bool decided = head is null;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT branch, protected FROM branch_rules "~
				"WHERE repository = (SELECT id FROM repositories WHERE name = ?)", repository))
			{
				string branch = row.peek!string(0);
				if (row.peek!bool(1))
					names ~= branch;
				decided = decided || branch == head;
			}
		if (decided == false)
			names ~= head;
		names.sort();
		return names;
	}
}

private:

/// Hook run for each branch or tag of a push, with its name, old commit, and new one.
// NOTE: The client makes up the old commit. Git refuses a wrong one after this, besides when deleting
immutable string HOOK = `#!/bin/sh
# Written by Tharsis each time it starts.
case "${THARSIS_PROTECTED?}" in
*":$1:"*) ;;
*) exit 0 ;;
esac
name=${1#refs/heads/}
refuse() {
	echo "$name is protected, so $1." >&2
	echo "The owner of the repository can change that in its settings." >&2
	exit 1
}
case $3 in
*[!0]*) ;;
*) refuse "it cannot be deleted" ;;
esac
case $2 in
*[!0]*) ;;
*) exit 0 ;;
esac
git --no-replace-objects merge-base --is-ancestor "$2" "$3" || refuse "its history cannot be rewritten"
`;

/// Write the hook to a folder, created if missing.
void writeHook(string folder)
{
	import std.file : mkdirRecurse, rename, write;
	import std.path : buildPath;
	mkdirRecurse(folder);
	string path = buildPath(folder, "update");
	// Sessions of SSH can still run the one from before
	string fresh = path ~ ".new";
	write(fresh, HOOK);
	version (Posix)
	{
		import std.conv : octal;
		import std.file : setAttributes;
		setAttributes(fresh, octal!700);
	}
	rename(fresh, path);
}

unittest
{
	import std.conv : text;
	import std.exception : assertThrown;
	import std.file : remove, rmdirRecurse, tempDir;
	import std.path : buildPath;
	import std.process : thisProcessID;

	string data = buildPath(tempDir, text("tharsis-protection-", thisProcessID));
	scope(exit) rmdirRecurse(data);
	Storage storage = new Storage(":memory:");
	scope(exit) storage.close();
	AccountStore accounts = new AccountStore(storage);
	Protections protections = new Protections(storage, accounts, data);
	// The one before gets replaced
	protections = new Protections(storage, accounts, data);

	assert(protections.list("alice/a", null) == []);
	assert(protections.list("alice/a", "main") == ["main"]);
	protections.set("alice/a", "dev", true);
	protections.set("alice/a", "main", false);
	assert(protections.list("alice/a", "main") == ["dev"]);
	assert(protections.list("alice/a", "trunk") == ["dev", "trunk"]);
	assert(protections.list("alice/b", "main") == ["main"]);
	protections.set("alice/a", "main", true);
	assert(protections.list("alice/a", "main") == ["dev", "main"]);
	protections.set("alice/a", "main", false);

	// The rule goes with the branch, over what is left of an earlier one
	protections.rename("alice/a", "dev", "main");
	assert(protections.list("alice/a", "main") == ["main"]);
	assert(protections.list("alice/a", null) == ["main"]);
	protections.rename("alice/a", "other", "main");
	assert(protections.list("alice/a", null) == []);
	protections.set("alice/a", "dev", true);
	protections.forget("alice/a", "dev");
	assert(protections.list("alice/a", null) == []);

	Guard guard = Guard.of(hooksPath(data), ["a", "b/c"]);
	assert(Guard.parse(hooksPath(data), guard.toString()).get == guard);
	guard.enforceHook();
	version (Posix)
	{
		import std.conv : octal;
		import std.file : setAttributes;
		setAttributes(buildPath(data, "hooks", "update"), octal!600);
		assertThrown(guard.enforceHook());
	}
	remove(buildPath(data, "hooks", "update"));
	assertThrown(guard.enforceHook());
}
