/// Access to a Git repository through the git executable.
///
/// Repository configuration is not trusted. Anything that could make git run
/// another program (textconv, external diffs, signature checks, lazy fetches,
/// hooks, merge drivers, filters, gc) has to stay turned off here.
module tharsis.git;

import core.time : days;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.array : join;
import std.conv : ConvException, to;
import std.datetime.systime : Clock, SysTime;
import std.datetime.timezone : UTC;
import std.process : Pid;
import std.stdio : File;
import std.string : indexOf, lastIndexOf, representation;
import std.typecons : Nullable, nullable;
import tharsis.chores : Chore;
import tharsis.stream : ProcessStream;

/// Thrown when git fails or answers something unexpected.
class GitException : Exception
{
	///
	this(string msg, string file = __FILE__, size_t line = __LINE__)
	{
		super(msg, file, line);
	}
}

/// Full object hash, as given by git.
struct ObjectId
{
	private string hex;

	/// Take the hash from git output. Throws if it is not one.
	static ObjectId parse(string text)
	{
		if (text.length != 40 && text.length != 64)
			throw new GitException("Bad object ID: " ~ text);
		foreach (char c; text)
			if ((c < '0' || c > '9') && (c < 'a' || c > 'f'))
				throw new GitException("Bad object ID: " ~ text);
		return ObjectId(text);
	}

	/// Full hash.
	string toString() const { return hex; }

	/// First 12 digits, for display.
	string brief() const { return hex[0 .. 12]; }
}

/// Branch, tag, or commit hash asked for by a user, safe to pass to git.
struct RevisionName
{
	private string name;

	/// Name from text, or null if git would read it as anything but a plain name.
	static Nullable!RevisionName parse(string text)
	{
		if (text.length == 0 || text[0] == '-' ||
			text.canFind("..") || text.canFind("@{"))
			return Nullable!RevisionName();
		foreach (char c; text)
			if (c <= ' ' || c == 0x7f || "~^:?*[\\".representation.canFind(c))
				return Nullable!RevisionName();
		return nullable(RevisionName(text));
	}

	///
	string toString() const { return name; }
}

/// Text to look for in files. Never empty.
struct SearchText
{
	/// Longest text, in bytes.
	enum size_t LENGTH_MAX = 200;

	private string line;

	/// Take text as it is, or null if it is blank, too long, or not a single line.
	static Nullable!SearchText parse(string text)
	{
		if (text.length > LENGTH_MAX)
			return Nullable!SearchText();
		bool blank = true;
		foreach (char c; text)
		{
			if (c == '\n' || c == '\r' || c == '\0')
				return Nullable!SearchText();
			if (c != ' ' && c != '\t')
				blank = false;
		}
		return blank ? Nullable!SearchText() : nullable(SearchText(text));
	}

	///
	string toString() const { return line; }
}
unittest
{
	foreach (string good; ["a", " a ", "\ta", "-e", "caf\xe9"])
		assert(SearchText.parse(good).get.toString() == good);
	foreach (string bad; [null, " ", "\t ", "a\nb", "a\r", "a\0", new string(201)])
		assert(SearchText.parse(bad).isNull, bad);
}

/// Branch name that is also safe to paste in a shell.
struct BranchName
{
	private string name;

	/// Name from text, or null if git would refuse it, or if it has other than
	/// letters, digits, and "-_./".
	static Nullable!BranchName parse(string text)
	{
		import std.ascii : isAlphaNum;
		if (text.length > 100 || text == "HEAD" || text.startsWith("-") || text.canFind(".."))
			return Nullable!BranchName();
		foreach (char c; text)
			if (isAlphaNum(c) == false && "-_./".canFind(c) == false)
				return Nullable!BranchName();
		Nullable!TreePath segments = TreePath.parse(text);
		if (segments.isNull || segments.get.isRoot)
			return Nullable!BranchName();
		string rest = text;
		while (rest !is null)
		{
			string segment = cut(rest, '/');
			if (segment.startsWith(".") || segment.endsWith(".") || segment.endsWith(".lock"))
				return Nullable!BranchName();
		}
		return nullable(BranchName(text));
	}

	///
	string toString() const { return name; }
}

/// Line telling what a repository is about. Can be empty.
struct Description
{
	/// Longest description, in bytes.
	enum size_t LENGTH_MAX = 500;

	private string line;

	/// Description from text without the spaces around it, or null if it is too
	/// long or not a single line.
	static Nullable!Description parse(string text)
	{
		import std.ascii : isControl;
		import std.string : strip;
		import std.utf : UTFException, validate;
		try
			validate(text);
		catch (UTFException)
			return Nullable!Description();
		text = text.strip;
		if (text.length > LENGTH_MAX)
			return Nullable!Description();
		foreach (char c; text)
			if (isControl(c))
				return Nullable!Description();
		return nullable(Description(text));
	}

	///
	string toString() const { return line; }
}
unittest
{
	assert(Description.init == Description.parse(" ").get);
	assert(Description.parse(" Café <b> ").get.toString() == "Café <b>");
	foreach (string bad; ["a\nb", "a\0", "\xe9", new string(501)])
		assert(Description.parse(bad).isNull, bad);
}

/// Relative path inside of a commit. Empty for its root.
struct TreePath
{
	private string path;

	/// Path from text, or null if a segment is empty, "." or "..".
	static Nullable!TreePath parse(string text)
	{
		if (text.length == 0)
			return nullable(TreePath());
		if (text.indexOf('\0') >= 0)
			return Nullable!TreePath();
		string rest = text;
		while (rest !is null)
		{
			string segment = cut(rest, '/');
			if (segment.length == 0 || segment == "." || segment == "..")
				return Nullable!TreePath();
		}
		return nullable(TreePath(text));
	}

	/// True for the root of the commit.
	bool isRoot() const { return path.length == 0; }

	/// Path of an entry in this directory.
	TreePath child(string name) const
	{
		return TreePath(isRoot ? name : path ~ "/" ~ name);
	}

	/// Path of the containing directory.
	TreePath parent() const
	{
		ptrdiff_t slash = path.lastIndexOf('/');
		return TreePath(slash < 0 ? null : path[0 .. slash]);
	}

	/// Last segment.
	string name() const { return path[path.lastIndexOf('/') + 1 .. $]; }

	///
	string toString() const { return path; }
}

/// Commit metadata.
struct Commit
{
	ObjectId id;
	ObjectId[] parents;
	string author;
	string email;
	/// Author date.
	SysTime time;
	/// Commit date, which rebasing changes.
	SysTime committed;
	/// Full message.
	string message;

	/// First line of the message.
	string subject() const
	{
		string rest = message;
		return cut(rest, '\n');
	}

	/// What it changed, for merges against the first parent.
	Span span() const
	{
		return Span(parents.length ? nullable(ObjectId(parents[0].hex)) : Nullable!ObjectId(), id);
	}
}

/// Two commits with the changes between them.
struct Span
{
	/// Null when starting from nothing.
	Nullable!ObjectId before;
	ObjectId after;
}

/// Commits that only one of two histories has.
struct Divergence
{
	size_t ahead;
	size_t behind;
}

/// Outcome of merging two commits.
struct Merge
{
	/// All files, with conflicts written into them unless clean.
	ObjectId tree;
	/// True if there are no conflicts.
	bool clean;
	/// Paths of files with conflicts. Git does not always know them.
	string[] conflicts;
}

/// Branch or tag pointing at a commit.
struct Ref
{
	enum Kind { branch, tag }
	Kind kind;
	/// Shortest unambiguous name.
	string name;
	/// Name among refs of the same kind.
	string path;
	ObjectId commit;
	/// Commit date, or tag date for annotated tags.
	SysTime time;
	/// First line of the tag or commit message.
	string subject;
}

/// Entry of a directory.
struct TreeEntry
{
	enum Kind { directory, file, symlink, submodule }
	Kind kind;
	ObjectId id;
	/// Bytes, 0 for directories and submodules.
	ulong size;
	string name;
}

/// Line of a file having what was searched for.
struct Match
{
	/// Line number, from 1.
	size_t line;
	string text;
}

/// Lines found in a file.
struct FileMatches
{
	string path;
	Match[] lines;
}

/// Lines of a file in a row that come from the same commit.
struct Blame
{
	/// First line, from 1.
	size_t line;
	size_t count;
	ObjectId commit;
	string author;
	/// Author date.
	SysTime time;
	/// Commit date, which rebasing changes.
	SysTime committed;
	/// First line of the message.
	string subject;
	/// Path of the file in that commit.
	TreePath path;
	/// Parent that already had the file, or null if there is none.
	Nullable!ObjectId before;
	/// Path of the file in that parent.
	TreePath beforePath;
}

/// Changed line counts for a file.
struct FileStat
{
	/// Path after the change.
	string path;
	/// Path before a rename, or null.
	string oldPath;
	/// True when there are no line counts.
	bool binary;
	ulong added;
	ulong deleted;
}

/// Line of a patch.
struct DiffLine
{
	enum Kind { context, added, deleted, hunk, note }
	Kind kind;
	/// Line number before the change, or 0.
	size_t oldLine;
	/// Line number after the change, or 0.
	size_t newLine;
	string text;
}

/// Changes to one file.
struct DiffFile
{
	/// Path after the change, or before it when deleted.
	string path;
	/// Path before the change. Null when new, or without changed lines.
	string oldPath;
	DiffLine[] lines;
}

/// Changes between two commits.
struct Diff
{
	DiffFile[] files;
	/// True when it was too big to read entirely.
	bool truncated;
}

/// Where the lines of some files are in another commit.
struct LineMap
{
	/// Paths in the other commit by path, null when deleted. Has only what changed.
	private string[string] paths;
	/// Changed lines by path.
	private DiffFile[string] files;

	/// Take a line of the file at path to where it is in the other commit. False if it
	/// changed or is gone.
	bool follow(ref string path, ref size_t line) const
	{
		const(string) *found = path in paths;
		if (found is null)
			return true;
		if (*found is null)
			return false;
		size_t moved = line;
		if (const(DiffFile) *file = path in files)
		{
			foreach (ref const DiffLine change; file.lines)
			{
				if (change.kind != DiffLine.Kind.deleted)
					continue;
				if (change.oldLine == line)
					return false;
				if (change.oldLine < line)
					moved--;
			}
			// In order, so each one pushes down the lines after it
			foreach (ref const DiffLine change; file.lines)
				if (change.kind == DiffLine.Kind.added && change.newLine <= moved)
					moved++;
		}
		path = *found;
		line = moved;
		return true;
	}
}

/// What cleaning up a repository could change.
struct Clutter
{
	/// Files holding an object each.
	size_t loose;
	/// Packs that can be joined.
	size_t packs;
	/// Unused objects that are due, see Repository.tidy.
	bool due;
}

/// Version of the protocol git talks to clients with.
enum WireProtocol { v0, v2 }

/// What a client wants to do, by the git command that answers it.
enum Service : string
{
	fetch = "upload-pack",
	push = "receive-pack",
}

/// Kind of archive, by the name git has for it, which is also its extension.
enum ArchiveFormat : string
{
	tarGz = "tar.gz",
	zip = "zip",
}

/// Branches that a push cannot delete or rewrite. See tharsis.protection for the hook.
struct Guard
{
	/// Absolute path of the folder with the hook
	private string hooks;
	/// Full names, each between colons
	private string refs;

	/// Guard for branches, with the hook in a folder.
	static Guard of(string hooks, string[] branches)
	{
		string refs = ":";
		foreach (string branch; branches)
			refs ~= "refs/heads/" ~ branch ~ ":";
		return Guard(hooks, refs);
	}

	/// Guard from what toString gave, or null if it is something else.
	static Nullable!Guard parse(string hooks, string text)
	{
		return text.startsWith(":") && text.endsWith(":") ? nullable(Guard(hooks, text)) : Nullable!Guard();
	}

	/// Branches as text without spaces, never empty.
	string toString() const { return refs; }

	/// Throw if git cannot run the hook, as it goes on without it then.
	void enforceHook() const
	{
		import std.path : buildPath;
		string path = buildPath(hooks, "update");
		version (Posix)
		{
			import core.sys.posix.unistd : access, X_OK;
			import std.string : toStringz;
			bool runs = access(path.toStringz, X_OK) == 0;
		}
		else
		{
			import std.file : exists;
			bool runs = exists(path);
		}
		if (runs == false)
			throw new GitException("Cannot run " ~ path ~ ", which protects branches");
	}
}

/// Repository on disk.
struct Repository
{
	/// Name in URLs.
	string name;
	/// Directory holding HEAD and objects.
	private string gitDir;
	/// Folder with more objects to read, or null.
	private string borrowed;

	///
	this(string name, string gitDir)
	{
		this.name = name;
		this.gitDir = gitDir;
	}

	/// Text of the description file, or null if it was never edited.
	string description() const
	{
		import std.file : exists, isFile, read;
		import std.path : buildPath;
		string path = buildPath(gitDir, "description");
		if (exists(path) == false || isFile(path) == false)
			return null;
		string text = cast(string)read(path, 1024);
		if (text.startsWith("Unnamed repository"))
			return null;
		return cut(text, '\n');
	}

	/// Change the description file.
	void describe(Description description) const
	{
		import std.file : remove, rename, write;
		import std.path : buildPath;
		import std.uuid : randomUUID;
		// Written elsewhere first, the file could be a link or be read meanwhile
		string path = buildPath(gitDir, "description-" ~ randomUUID().toString());
		scope(failure) remove(path);
		write(path, description.toString() ~ "\n");
		rename(path, buildPath(gitDir, "description"));
	}

	/// Folder for the files of releases, which can be missing. Git leaves it alone.
	string releaseFiles() const
	{
		import std.path : buildPath;
		return buildPath(gitDir, "release-files");
	}

	/// Make the existing directory a bare repository, with branch as the current one.
	void create(BranchName branch, Description description) const
	{
		describe(description);
		run(["init", "--bare", "--quiet", "--template=", "--initial-branch=" ~ branch.toString()]);
	}

	/// Make the missing directory a bare copy of source. Has what its clients can
	/// get, so nothing from rewritten branches.
	void copyFrom(ref const Repository source, Description description) const
	{
		Output output = execute(["git", "--no-pager"] ~ OPTIONS ~ ["-c", "clone.defaultRemoteName=origin",
			"-c", "transfer.bundleURI=false", "clone", "--quiet", "--bare", "--template=",
			// Otherwise takes the files as they are
			"--no-local", UPLOAD_PACK, "--", source.gitDir, gitDir]);
		if (output.status)
			throw new GitException("git clone failed in " ~ source.gitDir);
		// The path means nothing once either is renamed
		run(["config", "--remove-section", "remote.origin"]);
		describe(description);
	}

	/// Copy a branch of source, which can be this repository, to refs/pull/NUMBER/head.
	/// The commit it is at.
	ObjectId fetchPull(ref const Repository source, string branch, long number) const
	{
		string name = "refs/pull/" ~ number.to!string ~ "/head";
		Output output = execute(command(["fetch", "--quiet", "--force", "--no-tags", "--no-prune",
			"--no-write-fetch-head", "--no-auto-maintenance", "--no-recurse-submodules", UPLOAD_PACK, "--",
			source.gitDir, "refs/heads/" ~ branch ~ ":" ~ name], withoutHooks()));
		if (output.status)
			throw new GitException("git fetch failed in " ~ gitDir);
		return resolve(RevisionName.parse(name).get).get;
	}

	/// This repository, able to read the commits of other too.
	Repository borrowing(ref const Repository other) const
	{
		Repository both = Repository(name, gitDir);
		both.borrowed = other.objectsPath();
		return both;
	}

	/// Name of the checked out branch, or "HEAD" if there is none.
	string headName() const
	{
		string name = tryRun(["symbolic-ref", "-q", "--short", "HEAD"]);
		return name ? name : "HEAD";
	}

	/// Path of the checked out branch, even without commits, or null if there is none.
	string currentBranch() const
	{
		enum PREFIX = "refs/heads/";
		string name = tryRun(["symbolic-ref", "-q", "HEAD"]);
		return name.startsWith(PREFIX) ? name[PREFIX.length .. $] : null;
	}

	/// Commit that name points to, or null if there is none.
	Nullable!ObjectId resolve(RevisionName name) const
	{
		string hash = tryRun(["rev-parse", "--verify", "-q",
			"--end-of-options", name.toString() ~ "^{commit}"]);
		return hash ? nullable(ObjectId.parse(hash)) : Nullable!ObjectId();
	}

	/// Commit at the tip of a branch, or null if there is no such one.
	Nullable!ObjectId branch(string name) const
	{
		Nullable!RevisionName revision = RevisionName.parse("refs/heads/" ~ name);
		return revision.isNull ? Nullable!ObjectId() : resolve(revision.get);
	}

	/// Up to count commits reachable from start, newest first. Only those that changed path,
	/// unless it is the root.
	Commit[] log(ObjectId start, size_t count, size_t skip = 0, TreePath path = TreePath()) const
	{
		return log([start.toString()], count, skip, path);
	}

	/// Same as log, but by commit date, without going through all of the history.
	Commit[] recent(ObjectId start, size_t count, TreePath path = TreePath()) const
	{
		return log([start.toString()], count, 0, path, false);
	}

	/// Path of a file before commit renamed it to path, or null if it did not, or if it is a merge.
	Nullable!TreePath renamedFrom(ref const Commit commit, TreePath path) const
	{
		if (commit.parents.length != 1)
			return Nullable!TreePath();
		string[string] moves = parseMoves(run(diffCommand(commit.span, ["--name-status", "-z", "--diff-filter=R"])));
		foreach (string before, string after; moves)
			if (after == path.toString())
				return TreePath.parse(before);
		return Nullable!TreePath();
	}

	/// Up to count commits reachable from start but not from other, newest first.
	Commit[] logMissing(ObjectId start, ObjectId other, size_t count) const
	{
		return log([start.toString(), "^" ~ other.toString()], count, 0);
	}

	/// Count the commits start has and other lacks, and the other way around.
	Divergence divergence(ObjectId start, ObjectId other) const
	{
		string counts = run(["rev-list", "--count", "--left-right",
			start.toString() ~ "..." ~ other.toString(), "--"]);
		size_t ahead = cut(counts, '\t').to!size_t;
		return Divergence(ahead, cut(counts, '\n').to!size_t);
	}

	/// Newest commit that both histories have, or null if they are unrelated.
	Nullable!ObjectId mergeBase(ObjectId a, ObjectId b) const
	{
		string hash = tryRun(["merge-base", a.toString(), b.toString()]);
		return hash ? nullable(ObjectId.parse(hash)) : Nullable!ObjectId();
	}

	/// Merge from into another commit, without changing any branch. They must have
	/// history in common.
	// NOTE: Adds objects to the repository, even if nothing uses them after
	Merge merge(ObjectId into, ObjectId from) const
	{
		// Applies filters to files
		string[] config = ["-c", "merge.renormalize=false"];
		// Files with a driver get a conflict
		foreach (string name; configured("merge", "driver"))
			config ~= "--config-env=" ~ name ~ ".driver=THARSIS_FALSE";
		Output output = execute(command(["merge-tree", "--write-tree", "-z", "--name-only", "--no-messages",
			into.toString(), from.toString()], config));
		if (output.status != 0 && output.status != 1)
			throw new GitException("git merge-tree failed in " ~ gitDir);
		Merge merge;
		merge.clean = output.status == 0;
		merge.tree = ObjectId.parse(cut(output.text, '\0'));
		while (output.text.length)
			merge.conflicts ~= cut(output.text, '\0');
		return merge;
	}

	/// Commit the files of a merge of from into another, by account. The new commit,
	/// which no branch has yet.
	ObjectId commitMerge(ObjectId tree, ObjectId into, ObjectId from, string subject, string text,
		string account) const
	{
		Output output = execute(command(["commit-tree", "-p", into.toString(), "-p", from.toString(),
			"-m", subject, "-m", text, tree.toString()], ["-c", "i18n.commitEncoding=UTF-8"]),
			size_t.max, identity(account));
		if (output.status)
			throw new GitException("git commit-tree failed in " ~ gitDir);
		return ObjectId.parse(cut(output.text, '\n'));
	}

	/// Move a branch from one commit to another. False if it is not at the first anymore.
	/// Reflogs name account as the one who did it, and reason.
	bool moveBranch(string branch, ObjectId from, ObjectId to, string account, string reason) const
	{
		Output output = execute(command(["update-ref", "-m", reason, "refs/heads/" ~ branch,
			to.toString(), from.toString()], withoutHooks()), size_t.max, identity(account));
		if (output.status == 0)
			return true;
		Nullable!ObjectId tip = this.branch(branch);
		if (tip.isNull == false && tip.get == from)
			throw new GitException("git update-ref failed in " ~ gitDir);
		return false;
	}

	/// Make an existing branch the current one, by account.
	void switchTo(string branch, string account) const
	{
		update(["symbolic-ref", "-m", "switch to " ~ branch, "HEAD", "refs/heads/" ~ branch], account);
	}

	/// Rename an existing branch, by account. Stays the current one if it is. False if
	/// another branch has the name, or one that cannot exist next to it, like "a" and "a/b".
	bool renameBranch(string from, BranchName to, string account) const
	{
		string name = to.toString();
		foreach (ref Ref item; refs())
			if (item.kind == Ref.Kind.branch && item.path != from && (item.path == name ||
				item.path.startsWith(name ~ "/") || name.startsWith(item.path ~ "/")))
				return false;
		update(["branch", "-m", "--", from, name], account);
		return true;
	}

	/// Delete a branch, by account. False if it is not at tip anymore.
	bool deleteBranch(string branch, ObjectId tip, string account) const
	{
		Output output = execute(command(["update-ref", "-d", "refs/heads/" ~ branch, tip.toString()],
			withoutHooks()), size_t.max, identity(account));
		if (output.status == 0)
			return true;
		Nullable!ObjectId current = this.branch(branch);
		if (current.isNull == false && current.get == tip)
			throw new GitException("git update-ref failed in " ~ gitDir);
		return false;
	}

	/// True if a work tree has branch, whose files would not follow when it moves.
	bool isCheckedOut(string branch) const
	{
		string trees = run(["worktree", "list", "--porcelain", "-z"]);
		while (trees.length)
			if (cut(trees, '\0') == "branch refs/heads/" ~ branch)
				return true;
		return false;
	}

	/// Branches and tags, most recent first.
	Ref[] refs() const
	{
		return parseRefs(run(["for-each-ref", "--sort=-creatordate", "--format="~
			"%(refname)%00%(refname:short)%00%(objecttype)%00%(objectname)%00"~
			"%(*objecttype)%00%(*objectname)%00%(creatordate:unix)%00"~
			"%(contents:subject)",
			"refs/heads", "refs/tags"]));
	}

	/// Entry at path, or null if there is none. path must not be the root.
	Nullable!TreeEntry entry(ObjectId commit, TreePath path) const
	{
		TreeEntry[] found = parseTree(run(["ls-tree", "-z", "-l", "--full-tree",
			commit.toString(), "--", path.toString()]));
		if (found.length != 1)
			return Nullable!TreeEntry();
		return nullable(found[0]);
	}

	/// Entries of a tree or commit, directories first.
	TreeEntry[] tree(ObjectId id) const
	{
		import std.algorithm.mutation : SwapStrategy;
		import std.algorithm.sorting : sort;
		TreeEntry[] entries = parseTree(run(["ls-tree", "-z", "-l",
			"--full-tree", id.toString()]));
		entries.sort!((ref const TreeEntry a, ref const TreeEntry b) =>
			a.kind == TreeEntry.Kind.directory &&
			b.kind != TreeEntry.Kind.directory, SwapStrategy.stable);
		return entries;
	}

	/// Contents of a file.
	string blob(ObjectId id) const
	{
		return run(["cat-file", "blob", id.toString()]);
	}

	/// Start looking for text in the files of a commit at path, or anywhere for the root.
	/// Gives up to count lines of each, for parseMatches. Leaves out binary files. Only
	/// ignores the case of ASCII letters. The process ends with 1 if there is nothing.
	ProcessStream grep(ObjectId commit, SearchText text, bool matchCase, TreePath path, size_t count) const
	{
		string[] args = ["grep", "--threads=4", "--fixed-strings", "-I", "-z", "--line-number", "--full-name",
			"--max-count=" ~ count.to!string, "--no-column", "--no-color", "--no-textconv",
			"--no-recurse-submodules"];
		if (matchCase == false)
			args ~= "--ignore-case";
		args ~= ["-e", text.toString(), commit.toString(), "--"];
		if (path.isRoot == false)
			args ~= path.toString();
		return start(command(args), inputOf(null), environment());
	}

	/// Start looking for the commits that the lines of a file come from, for parseBlame. Follows renames.
	ProcessStream blame(ObjectId commit, TreePath path) const
	{
		// NOTE: An empty --ignore-revs-file= does not undo the one of the configuration
		return start(command(["blame", "--incremental", "--encoding=UTF-8", "--no-textconv", "--no-ignore-revs-file",
			commit.toString(), "--", path.toString()]), inputOf(null), environment());
	}

	/// Start packing the files of a commit into an archive, all in a folder. The process
	/// fails if some cannot be read, after part of the output.
	ProcessStream archive(ObjectId commit, ArchiveFormat format, string folder) const
	{
		string[] config = [
			// Git does this one by itself
			"-c", "tar.tar.gz.command=git archive gzip",
			// Files with export-subst can ask for the signature of the commit
			"-c", "gpg.program=false", "-c", "gpg.x509.program=false", "-c", "gpg.ssh.program=false",
			// Same archive on any server
			"-c", "tar.umask=0002", "-c", "core.autocrlf=false", "-c", "core.eol=lf"];
		foreach (string key; ["smudge", "process", "required"])
			foreach (string name; configured("filter", key))
				config ~= "--config-env=" ~ name ~ "." ~ key ~ "=" ~
					(key == "required" ? "THARSIS_FALSE" : "THARSIS_EMPTY");
		return start(command(["archive", "--format=" ~ format, "--prefix=" ~ folder ~ "/", commit.toString()],
			config), inputOf(null), environment());
	}

	/// Line counts for files changed in span.
	FileStat[] stats(Span span) const
	{
		return parseStats(run(diffCommand(span, ["--numstat", "-z"])));
	}

	/// Patch of the changes in span, reading up to limit bytes. Has context lines around
	/// each change, and only the files at paths unless null.
	Diff diff(Span span, size_t limit, uint context = 3, string[] paths = null) const
	{
		Output output = execute(command(diffCommand(span, ["--patch", "--unified=" ~ context.to!string]) ~ paths),
			limit);
		if (output.status && output.truncated == false)
			throw new GitException("git diff-tree failed in " ~ gitDir);
		return Diff(parsePatch(output.text), output.truncated);
	}

	/// Where the lines of the files at paths went between two commits.
	LineMap follow(ObjectId from, ObjectId to, string[] paths) const
	{
		/// Biggest patch to go through.
		enum size_t LIMIT = 16 * 1024 * 1024;
		Span span = Span(nullable(from), to);
		LineMap map;
		map.paths = parseMoves(run(diffCommand(span, ["--name-status", "-z"])));
		string[] changed;
		foreach (string path; paths)
			if (string *moved = path in map.paths)
				if (*moved)
					changed ~= path == *moved ? [path] : [path, *moved];
		if (changed.length == 0)
			return map;
		Diff diff = diff(span, LIMIT, 0, changed);
		if (diff.truncated)
			foreach (string path; paths)
				if (path in map.paths)
					map.paths[path] = null;
		foreach (ref DiffFile file; diff.files)
			// A file replaced by a link comes twice, deleted first
			if (file.oldPath && file.oldPath !in map.files)
				map.files[file.oldPath] = file;
		return map;
	}

	/// Branches and tags as told to a client about to fetch or push.
	string advertise(Service service, WireProtocol protocol) const
	{
		string[] options = ["--stateless-rpc", "--advertise-refs", gitDir];
		if (service == Service.fetch)
			options = "--strict" ~ options;
		return run(service ~ options, protocol);
	}

	/// Start answering a fetch request.
	ProcessStream uploadPack(File request, WireProtocol protocol) const
	{
		return start(command([Service.fetch, "--strict", "--stateless-rpc", gitDir]),
			request, environment(protocol));
	}

	/// Start answering a push request, within guard. Reflogs name pusher as the one who did it.
	ProcessStream receivePack(File request, string pusher, Guard guard) const
	{
		return start(command([Service.push, "--stateless-rpc", gitDir], pushConfig(guard)), request,
			pushVariables(pusher, guard));
	}

	/// Start answering a client on the standard input and output, as user. Pushes have
	/// up to pushLimit bytes, and stay within guard. Git inherits all files this process has open.
	Pid answer(Service service, WireProtocol protocol, string user, size_t pushLimit, Guard guard) const
	{
		import std.process : Config, spawnProcess;
		string[] line;
		string[string] variables;
		final switch (service)
		{
		case Service.fetch:
			line = command([service, "--strict", gitDir]);
			variables = environment(protocol);
			break;
		case Service.push:
			line = command([service, gitDir], pushConfig(guard) ~
				["-c", "receive.maxInputSize=" ~ pushLimit.to!string]);
			variables = pushVariables(user, guard);
			break;
		}
		return spawnProcess(line, variables, Config.inheritFDs);
	}

	/// Look for what tidy could change, where objects set aside before a time are due.
	Clutter clutter(SysTime due) const
	{
		import std.file : dirEntries, DirEntry, exists, SpanMode;
		import std.path : baseName, buildPath, extension, setExtension;

		Clutter found;
		foreach (DirEntry folder; dirEntries(objectsPath(), SpanMode.shallow))
		{
			string name = baseName(folder.name);
			if (name.length != 2 && name != "pack")
				continue;
			foreach (DirEntry file; dirEntries(folder.name, SpanMode.shallow))
			{
				if (name != "pack")
				{
					found.loose++;
					continue;
				}
				switch (extension(file.name))
				{
				case ".pack":
					if (exists(file.name.setExtension("keep")) == false &&
						exists(file.name.setExtension("mtimes")) == false)
						found.packs++;
					break;
				case ".mtimes":
					found.due = found.due || oldestTime(file.name) < due;
					break;
				default:
				}
			}
		}
		return found;
	}

	/// Why git cannot clean up here, or null.
	string untidy() const
	{
		// NOTE: An empty value does not turn it off, git tries to run that
		if (tryRun(["config", "--get", "gc.recentObjectsHook"]) !is null)
			return "gc.recentObjectsHook would run a program";
		if (tryRun(["config", "--bool", "--get", "extensions.preciousObjects"]) == "true")
			return "extensions.preciousObjects forbids it";
		return null;
	}

	/// Join packs and loose objects, setting unused ones aside. Remove those that
	/// earlier calls set aside before a time, unless null. Can take minutes.
	///
	/// Without a time, it can run alongside anything that needs only what refs have.
	/// Removing needs the repository alone, as a push could start to use such an
	/// object in the middle of it.
	void tidy(Chore chore, Nullable!SysTime due) const
	{
		import std.file : exists, remove, rmdirRecurse;
		import std.path : buildPath;

		string objects = objectsPath();
		string[string] variables = environment();
		void git(string[] args...)
		{
			chore.run(command(args, withoutHooks()), variables, inputOf(null));
		}
		dropLeftovers(objects, Clock.currTime - 1.days);
		git("pack-refs", "--all", "--prune");
		git("reflog", "expire", "--all");
		// Git goes by when objects were written, which can be years before they were
		// not used anymore. Those already aside keep the time of when they were put there
		touch(objects);
		if (due.isNull)
			git("repack", "-a", "-d", "-l", "-n", "-q", "--cruft");
		else
		{
			SysTime start = Clock.currTime;
			scope(failure) dropLeftovers(objects, start, false);
			// Knows commits that can be gone after, and is only there to be faster
			string info = buildPath(objects, "info");
			if (exists(buildPath(info, "commit-graph")))
				remove(buildPath(info, "commit-graph"));
			if (exists(buildPath(info, "commit-graphs")))
				rmdirRecurse(buildPath(info, "commit-graphs"));
			git("repack", "-a", "-d", "-l", "-n", "-q", "--cruft",
				"--cruft-expiration=" ~ due.get.toUnixTime.to!string);
		}
		git("commit-graph", "write", "--reachable", "--no-progress");
	}

	/// Keep commits that no ref has from being removed. Leaves out those already gone.
	void keep(Chore chore, const(ObjectId)[] commits) const
	{
		if (commits.length == 0)
			return;
		bool[string] wanted;
		string input;
		foreach (ref const ObjectId commit; commits)
		{
			wanted[commit.toString()] = true;
			input ~= commit.toString() ~ "\n";
		}
		string unused = chore.run(command(["rev-list", "--ignore-missing", "--stdin", "--not", "--all"]),
			environment(), inputOf(input.representation));
		string updates;
		while (unused.length)
		{
			string commit = cut(unused, '\n');
			if (commit in wanted)
				updates ~= "update refs/tharsis/commits/" ~ commit ~ " " ~ commit ~ "\n";
		}
		if (updates.length)
			chore.run(command(["update-ref", "--stdin"], withoutHooks()), environment(),
				inputOf(updates.representation));
	}

private:
	/// Run a command that changes refs, which must succeed. Reflogs name account.
	void update(string[] args, string account) const
	{
		Output output = execute(command(args, withoutHooks()), size_t.max, identity(account));
		if (output.status)
			throw new GitException("git " ~ args[0] ~ " failed in " ~ gitDir);
	}

	/// Folder having the objects.
	string objectsPath() const
	{
		string path = run(["rev-parse", "--path-format=absolute", "--git-path", "objects"]);
		return cut(path, '\n');
	}

	/// Up to count commits of a range, newest first. Only those that changed path, unless
	/// it is the root. Children come before their parents if graph is set, unless there is a path.
	Commit[] log(string[] range, size_t count, size_t skip, TreePath path = TreePath(), bool graph = true) const
	{
		string[] paths;
		if (path.isRoot == false)
			paths = [path.toString()];
		// Git goes through all of the history for this order
		else if (graph)
			range = "--topo-order" ~ range;
		return parseLog(run(["log", "-z", "--no-show-signature",
			"--no-color", "--encoding=UTF-8", "--no-patch",
			"--format=tformat:%H%x00%P%x00%an%x00%ae%x00%at%x00%ct%x00%B",
			"--max-count=" ~ count.to!string, "--skip=" ~ skip.to!string] ~ range ~ "--" ~ paths));
	}

	/// Start git with request as its input.
	/// HACK: dmd 2.112 crashes on array literals that are part of a new expression.
	static ProcessStream start(string[] command, File request, string[string] environment)
	{
		return new ProcessStream(command, request, environment);
	}

	/// Options to run git without any hook.
	string[] withoutHooks() const
	{
		string[] options = ["-c", "core.hooksPath=/dev/null"];
		// Git runs these since 2.54
		foreach (string name; configured("hook", "command"))
			options ~= "--config-env=" ~ name ~ ".enabled=THARSIS_FALSE";
		return options;
	}

	/// Variables to take a push of an account with, for the hook of guard.
	string[string] pushVariables(string account, Guard guard) const
	{
		string[string] variables = identity(account);
		variables["THARSIS_PROTECTED"] = guard.refs;
		return variables;
	}

	/// Options to take a push safely, within guard.
	string[] pushConfig(Guard guard) const
	{
		import std.path : baseName;
		guard.enforceHook();

		// See tharsis.cleanup for gc, which can run a program from the configuration
		string[] config = withoutHooks() ~ ["-c", "core.hooksPath=" ~ guard.hooks, "-c", "receive.autogc=false",
			// Updating a work tree runs its filters
			"-c", "receive.denyCurrentBranch=refuse"];
		// Left unset, git takes work trees for bare and updates the branch under them
		if (baseName(gitDir) == ".git" && tryRun(["config", "--bool", "core.bare"]) is null)
			config ~= ["-c", "core.bare=false"];
		return config;
	}

	/// Sections of configuration that set key, like "hook.NAME" for the kind "hook".
	string[] configured(string kind, string key) const
	{
		Output output = execute(command(["config", "-z", "--name-only", "--get-regexp",
			`^` ~ kind ~ `\..*\.` ~ key ~ `$`]));
		if (output.status != 0 && output.status != 1) // 1 when there are none
			throw new GitException("git config failed in " ~ gitDir);
		string[] sections;
		while (output.text.length)
			sections ~= cut(output.text, '\0')[0 .. $ - key.length - 1];
		return sections;
	}

	/// Arguments to compare the commits of span. Without a first one, the other
	/// must have no parents.
	static string[] diffCommand(Span span, string[] format)
	{
		string[] args = ["diff-tree", "-r", "-M", "--root", "--no-commit-id",
			"--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short",
			"--src-prefix=a/", "--dst-prefix=b/"] ~ format;
		if (span.before.isNull == false)
			args ~= span.before.get.toString();
		return args ~ span.after.toString() ~ "--";
	}

	/// What a git process answered.
	static struct Output
	{
		int status;
		bool truncated;
		string text;
	}

	/// Output of a command that must succeed.
	string run(string[] args, WireProtocol protocol = WireProtocol.v0) const
	{
		Output output = execute(command(args), size_t.max, environment(protocol));
		if (output.status)
			throw new GitException("git " ~ args[0] ~ " failed in " ~ gitDir);
		return output.text;
	}

	/// First line of output, or null if git answers no with status 1.
	string tryRun(string[] args) const
	{
		Output output = execute(command(args));
		if (output.status == 1)
			return null;
		if (output.status)
			throw new GitException("git " ~ args[0] ~ " failed in " ~ gitDir);
		return cut(output.text, '\n');
	}

	/// Configuration for all commands.
	// NOTE: Git's ownership check is off, by --git-dir for most commands and
	//       safe.directory for the others. The user picked the folder, and
	//       containers often map another owner.
	static immutable string[] OPTIONS = ["-c", "core.quotePath=false",
		"-c", "core.fsmonitor=false", "-c", "safe.directory=*",
		// Clients get what pages show, so no stashes or remote branches
		"-c", "transfer.hideRefs=refs/", "-c", "transfer.hideRefs=!refs/heads/",
		"-c", "transfer.hideRefs=!refs/tags/",
		// Pull requests can be fetched, but not pushed to
		"-c", "uploadpack.hideRefs=!refs/pull/",
		// Asks alternates for their refs, true is the program doing nothing
		"-c", "core.alternateRefsCommand=true"];

	/// Option to read from another repository like its clients do.
	// NOTE: Runs in a shell, which reads ! and * unless quoted
	enum UPLOAD_PACK = "--upload-pack=git '" ~ OPTIONS.join("' '") ~ "' upload-pack --strict";

	/// Command line to run git with args, and options from config.
	string[] command(string[] args, string[] config = null) const
	{
		return ["git", "--no-pager", "--literal-pathspecs", "--git-dir=" ~ gitDir] ~ OPTIONS ~ config ~ args;
	}

	/// Variables to run git with, on top of the current ones.
	string[string] environment(WireProtocol protocol = WireProtocol.v0) const
	{
		import std.array : replace;
		string[string] variables = [
			// Only from files. Configuration can replace a path by a URL running a program
			"GIT_ALLOW_PROTOCOL": "file",
			"THARSIS_FALSE": "false",
			"THARSIS_EMPTY": "",
			"LC_ALL": "C",
			"GIT_NO_LAZY_FETCH": "1",
			"GIT_OPTIONAL_LOCKS": "0",
			"GIT_TERMINAL_PROMPT": "0",
			"GIT_PROTOCOL": protocol == WireProtocol.v2 ? "version=2" : "",
		];
		if (borrowed) // Quoted, as it is a list
			variables["GIT_ALTERNATE_OBJECT_DIRECTORIES"] =
				`"` ~ borrowed.replace(`\`, `\\`).replace(`"`, `\"`) ~ `"`;
		return variables;
	}

	/// Variables to run git with as an account.
	string[string] identity(string account) const
	{
		string[string] variables = environment();
		foreach (string role; ["AUTHOR", "COMMITTER"])
		{
			variables["GIT_" ~ role ~ "_NAME"] = account;
			variables["GIT_" ~ role ~ "_EMAIL"] = account ~ "@tharsis";
		}
		return variables;
	}

	/// Run a git command line and read up to limit bytes, stopping it past that.
	/// Variables are those of environment when null.
	Output execute(string[] command, size_t limit = size_t.max, string[string] variables = null) const
	{
		import std.array : Appender;
		import std.process : Config, kill, pipeProcess, ProcessPipes, Redirect, wait;

		ProcessPipes pipes = pipeProcess(command,
			Redirect.stdin | Redirect.stdout, variables ? variables : environment(), Config.none);
		scope(failure)
		{
			kill(pipes.pid);
			wait(pipes.pid);
		}
		pipes.stdin.close();

		Output output;
		Appender!(ubyte[]) data;
		ubyte[] buffer = new ubyte[](64 * 1024);
		while (true)
		{
			ubyte[] chunk = pipes.stdout.rawRead(buffer);
			if (chunk.length == 0)
				break;
			if (data[].length + chunk.length > limit)
			{
				data.put(chunk[0 .. limit - data[].length]);
				output.truncated = true;
				kill(pipes.pid);
				break;
			}
			data.put(chunk);
		}
		pipes.stdout.close();
		output.status = wait(pipes.pid);
		output.text = cast(string)data[];
		return output;
	}
}

/// Remove and return text up to separator, or all of it. The rest is null once
/// no separator is left.
string cut(ref string text, char separator)
{
	ptrdiff_t at = text.indexOf(separator);
	string head = at < 0 ? text : text[0 .. at];
	text = at < 0 ? null : text[at + 1 .. $];
	return head;
}
unittest
{
	string text = "a//b";
	assert(cut(text, '/') == "a");
	assert(cut(text, '/') == "");
	assert(cut(text, '/') == "b");
	assert(text is null);
	text = "a/";
	assert(cut(text, '/') == "a");
	assert(text !is null && text.length == 0);
}

/// Lines from what Repository.grep gives, "commit:path\0line\0text\n" each. The last one can
/// be cut short.
FileMatches[] parseMatches(string text)
{
	FileMatches[] files;
	while (text.length)
	{
		string path = cut(text, '\0');
		string number = cut(text, '\0');
		if (text is null)
			break;
		cut(path, ':');
		if (files.length == 0 || files[$ - 1].path != path)
			files ~= FileMatches(path);
		files[$ - 1].lines ~= Match(number.to!size_t, cut(text, '\n'));
	}
	return files;
}
unittest
{
	assert(parseMatches(null) is null);
	string output = "12ab:a:b\0" ~ "1\0one\n12ab:a:b\0" ~ "20\0\n12ab:c\nd\0" ~ "3\0x\0y\n";
	FileMatches[] all = [FileMatches("a:b", [Match(1, "one"), Match(20, "")]), FileMatches("c\nd", [Match(3, "x\0y")])];
	assert(parseMatches(output) == all);
	assert(parseMatches(output[0 .. $ - 3])[1] == FileMatches("c\nd", [Match(3, "x")]));
	foreach (string partial; ["12", "12ab:e", "12ab:e\0", "12ab:e\0" ~ "4"])
		assert(parseMatches(output ~ partial) == all, partial);
}

/// Lines from what Repository.blame gives, in their order. The end can be cut short.
Blame[] parseBlame(string text)
{
	import std.algorithm.sorting : sort;

	Blame[] found;
	// Git only describes each commit once
	Blame[string] known;
	while (text.length)
	{
		// "commit line-in-commit line count", then "key value" lines up to the file name
		string line = cut(text, '\n');
		if (text is null)
			break;
		string id = cut(line, ' ');
		cut(line, ' ');
		Blame blame = known.get(id, Blame.init);
		blame.commit = ObjectId.parse(id);
		blame.line = cut(line, ' ').to!size_t;
		blame.count = line.to!size_t;
		blame.before.nullify();
		bool whole;
		while (whole == false && text.length)
		{
			line = cut(text, '\n');
			if (text is null)
				break;
			switch (cut(line, ' '))
			{
			case "author":
				blame.author = line;
				break;
			case "author-time":
				blame.time = parseTime(line);
				break;
			case "committer-time":
				blame.committed = parseTime(line);
				break;
			case "summary":
				blame.subject = line;
				break;
			case "previous":
				ObjectId before = ObjectId.parse(cut(line, ' '));
				Nullable!TreePath path = TreePath.parse(unquote(line));
				// Git can have paths that no page takes
				if (path.isNull)
					break;
				blame.before = before;
				blame.beforePath = path.get;
				break;
			case "filename":
				blame.path = TreePath.parse(unquote(line)).get(TreePath());
				whole = true;
				break;
			default:
			}
		}
		if (whole == false)
			break;
		known[id] = blame;
		found ~= blame;
	}
	found.sort!((ref const Blame a, ref const Blame b) => a.line < b.line);

	Blame[] joined;
	foreach (ref Blame blame; found)
	{
		if (joined.length)
		{
			Blame *last = &joined[$ - 1];
			if (last.commit == blame.commit && last.path == blame.path && last.line + last.count == blame.line)
			{
				last.count += blame.count;
				continue;
			}
		}
		joined ~= blame;
	}
	return joined;
}
unittest
{
	enum A = "0123456789012345678901234567890123456789";
	enum B = "abcdefabcdefabcdefabcdefabcdefabcdefabcd";
	assert(parseBlame(null) is null);
	string output = A ~ " 7 3 1\nauthor A b\nauthor-time 60\ncommitter-time 90\nsummary Two  words\n"~
		"previous " ~ B ~ " old name\n"~
		"filename new\n" ~
		B ~ " 1 1 1\nauthor filename x\nauthor-time 0\nsummary \nboundary\nfilename \"a\\tb\"\n" ~
		A ~ " 6 2 1\nprevious " ~ B ~ " old name\nfilename new\n" ~
		B ~ " 9 9 2\nfilename \"a\\tb\"\n";
	Blame[] all = parseBlame(output);
	assert(all.length == 3);
	assert(all[0].line == 1 && all[0].author == "filename x" && all[0].subject.length == 0);
	assert(all[0].path.toString() == "a\tb" && all[0].before.isNull);
	assert(all[1].line == 2 && all[1].count == 2 && all[1].commit.toString() == A);
	assert(all[1].author == "A b" && all[1].time.toUnixTime == 60 && all[1].subject == "Two  words");
	assert(all[1].committed.toUnixTime == 90);
	assert(all[1].before.get.toString() == B && all[1].beforePath.toString() == "old name");
	assert(all[2].line == 9 && all[2].count == 2 && all[2].author == "filename x");
	// Cut short anywhere
	foreach (size_t end; 0 .. output.length)
		assert(parseBlame(output[0 .. end]).length <= 3);
	assert(parseBlame(output[0 .. $ - 1]).length == 2);
}

private:

/// File to read data from as the input of a process. The process can answer before it
/// read everything, which two pipes could deadlock on.
File inputOf(const(ubyte)[] data)
{
	version (Posix)
		if (data.length == 0)
			return File("/dev/null", "rb");
	File input = File.tmpfile();
	input.rawWrite(data);
	input.rewind();
	return input;
}

/// Oldest time in a .mtimes file, which has when the objects of a pack were set aside.
/// The end of time if there is none.
SysTime oldestTime(string path)
{
	import std.bitmanip : bigEndianToNative;
	import std.file : read;

	// Signature, version, and hash, 4 bytes each. Then a time for each object, and two hashes
	enum size_t HEADER = 12;
	const(ubyte)[] data = cast(const(ubyte)[])read(path);
	if (data.length < HEADER || data[0 .. 4] != "MTME".representation || data[4 .. 8] != [0, 0, 0, 1])
		throw new GitException("Cannot read " ~ path);
	size_t end = 2 * (data[11] == 2 ? 32 : 20);
	uint oldest = uint.max;
	for (size_t at = HEADER; at + 4 + end <= data.length; at += 4)
	{
		ubyte[4] time = data[at .. at + 4];
		uint seconds = bigEndianToNative!uint(time);
		if (seconds < oldest)
			oldest = seconds;
	}
	return SysTime.fromUnixTime(oldest, UTC());
}

/// Make loose objects and packs look new, besides packs of unused objects.
void touch(string objects)
{
	import std.file : dirEntries, DirEntry, exists, FileException, setTimes, SpanMode;
	import std.path : baseName, extension, setExtension;

	SysTime now = Clock.currTime;
	foreach (DirEntry folder; dirEntries(objects, SpanMode.shallow))
	{
		string name = baseName(folder.name);
		if (name.length != 2 && name != "pack")
			continue;
		foreach (DirEntry file; dirEntries(folder.name, SpanMode.shallow))
		{
			if (name == "pack" && (extension(file.name) != ".pack" || exists(file.name.setExtension("mtimes"))))
				continue;
			try
				setTimes(file.name, now, now);
			catch (FileException ex)
				if (exists(file.name))
					throw ex;
		}
	}
}

/// Remove what stopped commands left among objects, either all from before a time, or
/// only from repacking since then.
void dropLeftovers(string objects, SysTime time, bool before = true)
{
	import std.file : dirEntries, DirEntry, FileException, remove, rmdirRecurse, SpanMode;
	import std.path : baseName, buildPath;

	foreach (string folder; before ? [objects, buildPath(objects, "pack")] : [buildPath(objects, "pack")])
		foreach (DirEntry entry; dirEntries(folder, SpanMode.shallow))
		{
			string name = baseName(entry.name);
			if (name.startsWith("tmp_") == false && name.startsWith(".tmp-") == false)
				continue;
			try
			{
				if ((entry.timeLastModified < time) != before)
					continue;
				if (entry.isSymlink == false && entry.isDir)
					rmdirRecurse(entry.name);
				else
					remove(entry.name);
			}
			catch (FileException) {} // Someone else was first
		}
}

/// Time from Unix seconds. Broken or absurd dates are clamped.
SysTime parseTime(string seconds)
{
	import std.algorithm.comparison : clamp;
	enum long YEAR_9999 = 253_402_300_799;
	long unix;
	try
		unix = seconds.to!long;
	catch (ConvException) {} // Old tools wrote commits without a usable date
	return SysTime.fromUnixTime(clamp(unix, 0L, YEAR_9999), UTC());
}

/// Commits from NUL-terminated fields, seven per commit.
Commit[] parseLog(string text)
{
	Commit[] commits;
	while (text.length)
	{
		Commit commit;
		commit.id = ObjectId.parse(cut(text, '\0'));
		string parents = cut(text, '\0');
		while (parents.length)
			commit.parents ~= ObjectId.parse(cut(parents, ' '));
		commit.author = cut(text, '\0');
		commit.email = cut(text, '\0');
		commit.time = parseTime(cut(text, '\0'));
		commit.committed = parseTime(cut(text, '\0'));
		commit.message = cut(text, '\0');
		while (commit.message.length && commit.message[$ - 1] == '\n')
			commit.message = commit.message[0 .. $ - 1];
		commits ~= commit;
	}
	return commits;
}

/// Refs from for-each-ref lines. Tags of anything but commits are left out.
Ref[] parseRefs(string text)
{
	Ref[] refs;
	while (text.length)
	{
		string line = cut(text, '\n');
		Ref item;
		string fullName = cut(line, '\0');
		item.kind = fullName.startsWith("refs/tags/") ? Ref.Kind.tag : Ref.Kind.branch;
		item.path = fullName[(item.kind == Ref.Kind.tag ? "refs/tags/" : "refs/heads/").length .. $];
		item.name = cut(line, '\0');
		string type = cut(line, '\0');
		string id = cut(line, '\0');
		string peeledType = cut(line, '\0');
		string peeledId = cut(line, '\0');
		item.time = parseTime(cut(line, '\0'));
		item.subject = line;
		if (type != "commit" && peeledType != "commit")
			continue;
		item.commit = ObjectId.parse(type == "commit" ? id : peeledId);
		refs ~= item;
	}
	return refs;
}

/// Entries from ls-tree, "mode type id size\tpath" each. Names lose their directory.
TreeEntry[] parseTree(string text)
{
	import std.string : stripLeft;
	TreeEntry[] entries;
	while (text.length)
	{
		string path = cut(text, '\0');
		string info = cut(path, '\t');
		TreeEntry entry;
		string mode = cut(info, ' ');
		string type = cut(info, ' ');
		entry.id = ObjectId.parse(cut(info, ' '));
		switch (type)
		{
		case "tree":
			entry.kind = TreeEntry.Kind.directory;
			break;
		case "commit":
			entry.kind = TreeEntry.Kind.submodule;
			break;
		default:
			entry.kind = mode == "120000" ?
				TreeEntry.Kind.symlink : TreeEntry.Kind.file;
			entry.size = info.stripLeft.to!ulong;
		}
		entry.name = path[path.lastIndexOf('/') + 1 .. $];
		entries ~= entry;
	}
	return entries;
}

/// Counts from --numstat -z, "added\tdeleted\tpath" each. Renames have an empty
/// path, followed by the old and new ones.
FileStat[] parseStats(string text)
{
	FileStat[] stats;
	while (text.length)
	{
		string path = cut(text, '\0');
		string added = cut(path, '\t');
		string deleted = cut(path, '\t');
		FileStat stat;
		if (added == "-")
			stat.binary = true;
		else
		{
			stat.added = added.to!ulong;
			stat.deleted = deleted.to!ulong;
		}
		if (path.length == 0)
		{
			stat.oldPath = cut(text, '\0');
			path = cut(text, '\0');
		}
		stat.path = path;
		stats ~= stat;
	}
	return stats;
}

/// Paths after a change by those before, from --name-status -z. Null when deleted.
string[string] parseMoves(string text)
{
	string[string] moves;
	while (text.length)
	{
		string status = cut(text, '\0');
		string path = cut(text, '\0');
		switch (status.length ? status[0] : ' ')
		{
		case 'A':
			break;
		case 'D':
			moves[path] = null;
			break;
		case 'R':
			moves[path] = cut(text, '\0');
			break;
		default:
			moves[path] = path;
		}
	}
	return moves;
}

/// Files of a unified diff, which can end abruptly.
DiffFile[] parsePatch(string text)
{
	DiffFile[] files;
	size_t oldLine, newLine;
	bool inHunks;
	while (text.length)
	{
		string line = cut(text, '\n');
		if (line.startsWith("diff --git "))
		{
			DiffFile file;
			// Placeholder for files without --- and +++ lines
			ptrdiff_t at = line.lastIndexOf(line.endsWith('"') ? ` "b/` : " b/");
			file.path = at < 0 ? line : parsePatchPath(line[at + 1 .. $]);
			files ~= file;
			inHunks = false;
			continue;
		}
		if (files.length == 0)
			continue;

		DiffFile *file = &files[$ - 1];
		if (line.startsWith("@@ "))
		{
			inHunks = true;
			parseHunk(line, oldLine, newLine);
			file.lines ~= DiffLine(DiffLine.Kind.hunk, 0, 0, line);
			continue;
		}
		if (inHunks == false)
		{
			if (line.startsWith("--- ") || line.startsWith("+++ "))
			{
				if (line[4 .. $] == "/dev/null")
					continue;
				file.path = parsePatchPath(line[4 .. $]);
				if (line[0] == '-')
					file.oldPath = file.path;
			}
			else if (line.startsWith("index ") == false)
				file.lines ~= DiffLine(DiffLine.Kind.note, 0, 0, line);
			continue;
		}

		switch (line.length ? line[0] : ' ')
		{
		case '+':
			file.lines ~= DiffLine(DiffLine.Kind.added, 0, newLine++, line[1 .. $]);
			break;
		case '-':
			file.lines ~= DiffLine(DiffLine.Kind.deleted, oldLine++, 0, line[1 .. $]);
			break;
		case '\\':
			file.lines ~= DiffLine(DiffLine.Kind.note, 0, 0, line[1 .. $]);
			break;
		default:
			file.lines ~= DiffLine(DiffLine.Kind.context, oldLine++, newLine++,
				line.length ? line[1 .. $] : line);
		}
	}
	return files;
}

/// Path as git shows it, which quotes odd ones like in C.
string unquote(string text)
{
	enum ESCAPES = `abtnvfr"\`;
	enum ESCAPED = "\a\b\t\n\v\f\r\"\\";
	if (text.startsWith(`"`) == false)
		return text;
	string path;
	for (size_t i = 1; i < text.length && text[i] != '"'; i++)
	{
		if (text[i] != '\\' || i + 1 == text.length)
		{
			path ~= text[i];
			continue;
		}
		i++;
		ptrdiff_t escape = ESCAPES.indexOf(text[i]);
		if (escape >= 0)
			path ~= ESCAPED[escape];
		else if (i + 3 <= text.length)
		{
			path ~= cast(char)text[i .. i + 3].to!ubyte(8);
			i += 2;
		}
	}
	return path;
}

/// Path from a patch line without its "a/" or "b/".
string parsePatchPath(string text)
{
	// A tab ends names having spaces
	string path = text.startsWith(`"`) ? unquote(text) : cut(text, '\t');
	return path.length >= 2 ? path[2 .. $] : path;
}
unittest
{
	assert(parsePatchPath("b/x y\t") == "x y");
	assert(parsePatchPath(`"b/\"\\\t\001é"`) == "\"\\\t\x01é");
	assert(parsePatchPath(`"b/\0`) == "");
	assert(parsePatchPath("") == "");

	DiffFile[] files = parsePatch(
		`diff --git "a/\"" "b/\""` ~ "\nnew file mode 100644\n"~
		`diff --git a/x "b/\t b/"` ~ "\nrename from x\n"~
		`diff --git "a/\t" "b/\t"` ~ "\n" ~ `--- "a/\t"` ~ "\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n");
	assert(files.length == 3);
	assert(files[0].path == `"`);
	assert(files[1].path == "\t b/");
	assert(files[2].path == "\t" && files[2].lines.length == 2);
	assert(files[0].oldPath is null && files[2].oldPath == "\t");
	files = parsePatch("diff --git a/x b/y\n--- a/x\n+++ b/y\ndiff --git a/z b/z\n--- /dev/null\n+++ b/z\n");
	assert(files[0].oldPath == "x" && files[0].path == "y");
	assert(files[1].oldPath is null && files[1].path == "z");
}

/// Get the first line numbers from "@@ -1,2 +3,4 @@".
void parseHunk(string line, out size_t oldLine, out size_t newLine)
{
	cut(line, '-');
	string before = cut(line, ' ');
	cut(line, '+');
	string after = cut(line, ' ');
	// Cut short by the size limit
	if (before.length == 0 || after.length == 0)
		return;
	oldLine = cut(before, ',').to!size_t;
	newLine = cut(after, ',').to!size_t;
}

unittest
{
	assert(RevisionName.parse("feature/x").isNull == false);
	assert(RevisionName.parse("v1.0").isNull == false);
	foreach (string bad; ["", "-x", "a..b", "HEAD~1", "a:b", ":/x", "a b", "@{u}", "a\n"])
		assert(RevisionName.parse(bad).isNull, bad);
}
unittest
{
	foreach (string good; ["main", "feature/x-1", "v1.0", "a/HEAD"])
		assert(BranchName.parse(good).get.toString() == good);
	foreach (string bad; ["", "HEAD", "-x", "a..b", ".a", "a/.b", "a.", "a./b", "a.lock", "a.lock/b",
		"/a", "a/", "a//b", "a b", "a;b", "$(a)", "a\n", "é", new string(101)])
		assert(BranchName.parse(bad).isNull, bad);
}
unittest
{
	assert(TreePath.parse("").get.isRoot);
	assert(TreePath.parse("a/b").get.name == "b");
	assert(TreePath.parse("a/b").get.parent.toString() == "a");
	assert(TreePath.parse("a").get.parent.isRoot);
	foreach (string bad; ["/", "/a", "a/", "a//b", "..", "a/../b", "./a", "a\0b"])
		assert(TreePath.parse(bad).isNull, bad);
}
unittest
{
	enum A = "0123456789012345678901234567890123456789";
	enum B = "abcdefabcdefabcdefabcdefabcdefabcdefabcd";
	Commit[] commits = parseLog(
		A ~ "\0" ~ B ~ " " ~ A ~ "\0dd\0d@d\x0060\x0090\0Subject\n\nBody\n\0" ~
		B ~ "\0\0\0\0\0\0\0");
	assert(commits.length == 2);
	assert(commits[0].parents.length == 2);
	assert(commits[0].time.toUnixTime == 60);
	assert(commits[0].committed.toUnixTime == 90);
	assert(commits[0].subject == "Subject");
	assert(commits[0].message == "Subject\n\nBody");
	assert(commits[1].parents.length == 0);

	TreeEntry[] entries = parseTree(
		"100644 blob " ~ A ~ "      12\tdir/a\tb\0" ~
		"040000 tree " ~ B ~ "       -\tsrc\0" ~
		"160000 commit " ~ B ~ "       -\tsub\0");
	assert(entries.length == 3);
	assert(entries[0].name == "a\tb");
	assert(entries[0].size == 12);
	assert(entries[1].kind == TreeEntry.Kind.directory);
	assert(entries[2].kind == TreeEntry.Kind.submodule);
}
unittest
{
	FileStat[] stats = parseStats("1\t2\ta\0-\t-\tb.png\x000\t0\t\0old\0new\0");
	assert(stats.length == 3);
	assert(stats[0].added == 1 && stats[0].deleted == 2);
	assert(stats[1].binary && stats[1].path == "b.png");
	assert(stats[2].oldPath == "old" && stats[2].path == "new");
}
unittest
{
	LineMap map;
	map.paths = parseMoves("M\0a\0D\0gone\0A\0new\0R090\0old\0moved\0");
	assert(map.paths == ["a": "a", "gone": null, "old": "moved"]);
	// Lines 3 and 4 become three others, two come after 6, and 8 goes
	foreach (ref DiffFile file; parsePatch("diff --git a/a b/a\n--- a/a\n+++ b/a\n"~
		"@@ -3,2 +3,3 @@\n-3\n-4\n+x\n+x\n+x\n@@ -6,0 +8,2 @@\n+x\n+x\n@@ -8 +11,0 @@\n-8\n"))
		map.files[file.oldPath] = file;
	size_t[size_t] expected = [1: 1, 2: 2, 3: 0, 4: 0, 5: 6, 6: 7, 7: 10, 8: 0, 9: 11, 100: 102];
	foreach (size_t before, size_t after; expected)
	{
		string path = "a";
		size_t line = before;
		assert(map.follow(path, line) == (after != 0) && line == (after ? after : before));
	}
	string path = "old";
	size_t line = 5;
	assert(map.follow(path, line) && path == "moved" && line == 5);
	path = "other";
	assert(map.follow(path, line) && path == "other" && line == 5);
	path = "gone";
	assert(map.follow(path, line) == false && path == "gone");
}
unittest
{
	// Changed lines can look like headers
	DiffFile[] files = parsePatch(
		"diff --git a/x y b/x y\nindex 1..2 100644\n--- a/x y\t\n+++ b/x y\t\n"~
		"@@ -1,2 +1,2 @@ void f()\n--- a/old\n+++ b/new\n same\n"~
		"\\ No newline at end of file\n"~
		"diff --git a/bin b/bin\nBinary files a/bin and b/bin differ\n");
	assert(files.length == 2);
	assert(files[0].path == "x y");
	assert(files[0].lines.length == 5);
	assert(files[0].lines[1] == DiffLine(DiffLine.Kind.deleted, 1, 0, "-- a/old"));
	assert(files[0].lines[2] == DiffLine(DiffLine.Kind.added, 0, 1, "++ b/new"));
	assert(files[0].lines[3] == DiffLine(DiffLine.Kind.context, 2, 2, "same"));
	assert(files[1].path == "bin");
	assert(files[1].lines[0].kind == DiffLine.Kind.note);
	assert(parsePatch("diff --git a/x b/x\n@@ -1").length == 1);
}
