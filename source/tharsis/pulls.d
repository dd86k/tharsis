/// Pull requests and what was said about them.
module tharsis.pulls;

import std.conv : to;
import std.datetime.systime : Clock, SysTime;
import std.typecons : Nullable, nullable;
import d2sqlite3;
import tharsis.accounts : Account, AccountStore;
import tharsis.database : Storage;
import tharsis.git : Description, ObjectId;

/// Title of a pull request or release, a line that is not empty.
struct Title
{
	/// Longest title, in bytes.
	enum size_t LENGTH_MAX = 200;

	private string line;

	/// Title from text without the spaces around it, or null if it is not one.
	static Nullable!Title parse(string text)
	{
		Nullable!Description line = Description.parse(text);
		if (line.isNull || line.get == Description() || line.get.toString().length > LENGTH_MAX)
			return Nullable!Title();
		return nullable(Title(line.get.toString()));
	}

	///
	string toString() const { return line; }
}
unittest
{
	assert(Title.parse(" Fix <b> ").get.toString() == "Fix <b>");
	foreach (string bad; [null, " ", "a\nb", "\xe9", new string(201)])
		assert(Title.parse(bad).isNull, bad);
}

/// Markdown that someone wrote in a form. Can be empty.
struct Remark
{
	/// Longest remark, in bytes.
	enum size_t LENGTH_MAX = 64 * 1024;

	private string text;

	/// Remark from text with Unix line breaks, or null if it is too long or not text.
	static Nullable!Remark parse(string text)
	{
		import std.algorithm.searching : canFind;
		import std.array : replace;
		import std.string : stripRight;
		import std.utf : UTFException, validate;
		try
			validate(text);
		catch (UTFException)
			return Nullable!Remark();
		text = text.replace("\r\n", "\n").stripRight;
		if (text.length > LENGTH_MAX || text.canFind('\0'))
			return Nullable!Remark();
		return nullable(Remark(text));
	}

	///
	string toString() const { return text; }

	///
	bool isEmpty() const { return text.length == 0; }
}
unittest
{
	assert(Remark.parse("  a\r\nb\n\n").get.toString() == "  a\nb");
	assert(Remark.parse(" \r\n").get.isEmpty);
	foreach (string bad; ["\xe9", "a\0", new string(Remark.LENGTH_MAX + 1)])
		assert(Remark.parse(bad).isNull);
}

/// What became of a pull request.
enum PullState { open, closed, merged }

/// Request to merge a branch into one of a repository.
struct Pull
{
	/// Unique among all repositories.
	long id;
	/// Full name of the repository it is for.
	string repository;
	/// Unique in that repository.
	long number;
	/// Account that made it. Has no name once deleted.
	long authorId;
	string author;
	SysTime created;
	PullState state;
	string title;
	string description;
	/// Full name of the repository having the changes, or null once deleted.
	string source;
	string sourceBranch;
	/// Branch to merge into.
	string branch;
	/// Newest commit in common with that branch.
	ObjectId base;
	/// Last commit to merge.
	ObjectId head;

	/// Commit having the lines on a side of the changes.
	ObjectId commit(Side side) const
	{
		return side == Side.before ? base : head;
	}
}

/// Side of a change. Unchanged lines are on both, but count as after it.
enum Side { before, after }

/// Line of a file on a side of the changes of a pull request.
struct Place
{
	Side side;
	/// Commit having the line.
	ObjectId commit;
	string path;
	size_t line;
}

/// Line of a pull request that has comments.
struct PullThread
{
	/// Unique among all repositories.
	long id;
	/// Last known place. The commit is an older one if the line changed since.
	Place place;
	/// The line and some before it, see packLines.
	string excerpt;
}

/// Something that happened to a pull request.
struct PullEvent
{
	enum Kind { comment, approved, rejected, updated, closed, reopened, merged }
	long id;
	Kind kind;
	/// Account that did it. Zero without a name if nobody did, or once deleted.
	long authorId;
	string author;
	SysTime created;
	/// Markdown of a comment or review.
	string body;
	/// Commit of a review, update, or merge. Merges by hand have none.
	Nullable!ObjectId commit;
	/// Thread the comment is in, or 0 if it is not about a line.
	long thread;
}

/// Pull requests in the database. Safe to use from several threads.
final class PullStore
{
	/// Keep pull requests in storage, next to accounts.
	this(Storage storage, AccountStore accounts)
	{
		this.storage = storage;
		this.accounts = accounts;
	}

	/// Take the next number for a pull request of a repository. Never gives one again.
	long reserve(string repository)
	{
		long number;
		storage.transact(()
		{
			long id = accounts.knownRepository(repository);
			database.execute("UPDATE repositories SET last_pull = last_pull + 1 WHERE id = ?", id);
			number = database.execute("SELECT last_pull FROM repositories WHERE id = ?", id).oneValue!long;
		});
		return number;
	}

	/// Add a new open pull request. False if there is one for the same branches.
	bool add(Pull pull)
	{
		bool added;
		storage.transact(()
		{
			if (hasTwin(pull))
				return;
			database.execute("INSERT INTO pulls (repository, number, author, created, state, title, description, "~
				"source, source_branch, branch, base, head) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
				accounts.knownRepository(pull.repository), pull.number, pull.authorId,
				Clock.currTime.toUnixTime, PullState.open.to!string, pull.title, column(pull.description),
				accounts.knownRepository(pull.source), pull.sourceBranch, pull.branch,
				pull.base.toString(), pull.head.toString());
			added = true;
		});
		return added;
	}

	/// True if another open pull request is for the same branches.
	bool hasTwin(Pull pull)
	{
		synchronized (storage)
			foreach (ref Pull other; select("WHERE pulls.state = 'open' AND repositories.name = ? "~
				"AND sources.name = ? AND source_branch = ? AND branch = ?",
				pull.repository, pull.source, pull.sourceBranch, pull.branch))
				if (other.id != pull.id)
					return true;
		return false;
	}

	/// Pull request of a repository, or null if there is none.
	Nullable!Pull find(string repository, long number)
	{
		synchronized (storage)
		{
			Pull[] found = select("WHERE repositories.name = ? AND number = ?", repository, number);
			return found.length ? nullable(found[0]) : Nullable!Pull();
		}
	}

	/// Pull requests of a repository, either open or not, newest first.
	Pull[] list(string repository, bool open, size_t count, size_t skip)
	{
		synchronized (storage)
			return select("WHERE repositories.name = ? AND (pulls.state = 'open') = ? "~
				"ORDER BY number DESC LIMIT ? OFFSET ?", repository, open, count, skip);
	}

	/// Count the pull requests of a repository, either open or not.
	size_t count(string repository, bool open)
	{
		synchronized (storage)
			return database.execute("SELECT count(*) FROM pulls WHERE (state = 'open') = ? AND repository = "~
				"(SELECT id FROM repositories WHERE name = ?)", open, repository).oneValue!size_t;
	}

	/// Open pull requests made by an account, newest first.
	Pull[] openBy(long author)
	{
		synchronized (storage)
			return select("WHERE pulls.state = 'open' AND pulls.author = ? ORDER BY pulls.id DESC", author);
	}

	/// Open pull requests of others that an account did not review since they last changed,
	/// newest first. Only for repositories that it owns or was allowed to push to.
	/// NOTE: Admins can push to all others too, which does not count here.
	Pull[] waitingFor(ref const Account account)
	{
		synchronized (storage)
			return select("WHERE pulls.state = 'open' AND pulls.author IS NOT ?1 "~
				"AND (substr(repositories.name, 1, length(?2)) = ?2 OR EXISTS (SELECT 1 FROM members "~
				"WHERE members.repository = pulls.repository AND account = ?1 AND can_write)) "~
				"AND NOT EXISTS (SELECT 1 FROM pull_events WHERE pull = pulls.id AND pull_events.author = ?1 "~
				"AND kind IN ('approved', 'rejected') AND revision = pulls.head) "~
				"ORDER BY pulls.id DESC", account.id, account.name ~ "/");
	}

	/// Open pull requests that a push to a repository can change.
	Pull[] affectedBy(string repository)
	{
		synchronized (storage)
			return select("WHERE pulls.state = 'open' AND ?1 IN (repositories.name, sources.name) "~
				"ORDER BY pulls.id", repository);
	}

	/// Commits that the pages of a repository's pull requests need or link to.
	ObjectId[] mentioned(string repository)
	{
		ObjectId[] commits;
		synchronized (storage)
			foreach (Row row; database.execute("WITH mine AS (SELECT pulls.id, base, head FROM pulls "~
				"JOIN repositories ON repositories.id = pulls.repository WHERE repositories.name = ?) "~
				"SELECT base FROM mine UNION SELECT head FROM mine "~
				"UNION SELECT revision FROM pull_events WHERE revision IS NOT NULL AND pull IN (SELECT id FROM mine) "~
				"UNION SELECT revision FROM pull_threads WHERE pull IN (SELECT id FROM mine)", repository))
				commits ~= ObjectId.parse(row.peek!string(0));
		return commits;
	}

	/// What happened to a pull request, oldest first.
	PullEvent[] events(long id)
	{
		PullEvent[] events;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT pull_events.id, kind, author, accounts.name, "~
				"pull_events.created, body, revision, thread "~
				"FROM pull_events LEFT JOIN accounts ON accounts.id = pull_events.author "~
				"WHERE pull = ? ORDER BY pull_events.id", id))
			{
				string commit = row.peek!string(6);
				events ~= PullEvent(row.peek!long(0), row.peek!string(1).to!(PullEvent.Kind), row.peek!long(2),
					row.peek!string(3), toTime(row.peek!long(4)), row.peek!string(5),
					commit ? nullable(ObjectId.parse(commit)) : Nullable!ObjectId(), row.peek!long(7));
			}
		return events;
	}

	/// Lines of a pull request that have comments, oldest first.
	PullThread[] threads(long id)
	{
		PullThread[] threads;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT id, side, revision, path, line, excerpt FROM pull_threads "~
				"WHERE pull = ? ORDER BY id", id))
				threads ~= PullThread(row.peek!long(0), Place(row.peek!string(1).to!Side,
					ObjectId.parse(row.peek!string(2)), row.peek!string(3), row.peek!size_t(4)), row.peek!string(5));
		return threads;
	}

	/// Add a comment. Its ID.
	long comment(long id, long author, Remark remark)
	{
		synchronized (storage)
			return addEvent(id, nullable(author), PullEvent.Kind.comment, remark.toString());
	}

	/// Add a comment about a line, after others there. Its ID, or 0 if the commit
	/// having it is not of the pull request anymore.
	long comment(Pull pull, Place place, string excerpt, long author, Remark remark)
	{
		long comment;
		storage.transact(()
		{
			Nullable!Pull current = find(pull.repository, pull.number);
			if (current.isNull || current.get.id != pull.id || current.get.commit(place.side) != place.commit)
				return;
			long thread;
			foreach (ref PullThread other; threads(pull.id))
				if (other.place == place)
					thread = other.id;
			if (thread == 0)
			{
				database.execute("INSERT INTO pull_threads (pull, side, revision, path, line, excerpt) "~
					"VALUES (?, ?, ?, ?, ?, ?)", pull.id, place.side.to!string, place.commit.toString(),
					place.path, place.line, column(excerpt));
				thread = database.lastInsertRowid;
			}
			comment = addEvent(pull.id, nullable(author), PullEvent.Kind.comment, remark.toString(), null, thread);
		});
		return comment;
	}

	/// Add a comment to a thread. Its ID, or 0 if the pull request has no such thread.
	long reply(long id, long thread, long author, Remark remark)
	{
		synchronized (storage)
		{
			if (database.execute("SELECT count(*) FROM pull_threads WHERE id = ? AND pull = ?",
				thread, id).oneValue!long == 0)
				return 0;
			return addEvent(id, nullable(author), PullEvent.Kind.comment, remark.toString(), null, thread);
		}
	}

	/// Add a review of an open pull request, approving it or asking for changes. Its ID,
	/// or 0 if pull changed since it was read.
	long review(Pull pull, long author, bool approved, Remark remark)
	{
		synchronized (storage)
			return isCurrent(pull) ? addEvent(pull.id, nullable(author), approved ? PullEvent.Kind.approved :
				PullEvent.Kind.rejected, remark.toString(), pull.head.toString()) : 0;
	}

	/// Change where the line of a thread is.
	void moveThread(long thread, Place place)
	{
		synchronized (storage)
			database.execute("UPDATE pull_threads SET side = ?, revision = ?, path = ?, line = ? WHERE id = ?",
				place.side.to!string, place.commit.toString(), place.path, place.line, thread);
	}

	/// Change the state from one to another. False if it was not in the first, or if
	/// an open one has the same branches. The author is null when nobody asked for it.
	/// Merges can have a commit.
	bool change(Pull pull, PullState from, PullState to, Nullable!long author, string commit = null)
	{
		bool changed;
		storage.transact(()
		{
			if (to == PullState.open && hasTwin(pull))
				return;
			database.execute("UPDATE pulls SET state = ? WHERE id = ? AND state = ?",
				to.to!string, pull.id, from.to!string);
			if (database.changes == 0)
				return;
			final switch (to)
			{
			case PullState.open:   addEvent(pull.id, author, PullEvent.Kind.reopened, ""); break;
			case PullState.closed: addEvent(pull.id, author, PullEvent.Kind.closed, "");   break;
			case PullState.merged: addEvent(pull.id, author, PullEvent.Kind.merged, "", commit); break;
			}
			changed = true;
		});
		return changed;
	}

	/// Merge an open pull request as author, where work moves the branch to commit.
	/// False if work is, or without calling it if pull changed since it was read.
	bool merge(Pull pull, long author, ObjectId commit, scope bool delegate() work)
	{
		// Until the end, otherwise PullSync can be first to notice the merge
		synchronized (storage)
		{
			return isCurrent(pull) && work() &&
				change(pull, PullState.open, PullState.merged, nullable(author), commit.toString());
		}
	}

	/// Change what it says.
	void edit(long id, Title title, Remark description)
	{
		synchronized (storage)
			database.execute("UPDATE pulls SET title = ?, description = ? WHERE id = ?",
				title.toString(), column(description.toString()), id);
	}

	/// Follow a branch of a repository to its new name, besides in merged pull requests.
	void renameBranch(string repository, string from, string to)
	{
		storage.transact(()
		{
			long id = accounts.knownRepository(repository);
			database.execute("UPDATE pulls SET branch = ? WHERE repository = ? AND branch = ? "~
				"AND state != 'merged'", to, id, from);
			database.execute("UPDATE pulls SET source_branch = ? WHERE source = ? AND source_branch = ? "~
				"AND state != 'merged'", to, id, from);
		});
	}

	/// Change what it would merge.
	void move(Pull pull, ObjectId base, ObjectId head)
	{
		storage.transact(()
		{
			database.execute("UPDATE pulls SET base = ?, head = ? WHERE id = ?",
				base.toString(), head.toString(), pull.id);
			if (head != pull.head)
				addEvent(pull.id, Nullable!long(), PullEvent.Kind.updated, "", head.toString());
		});
	}

private:
	Storage storage;
	AccountStore accounts;

	/// Database, which has to be synchronized on.
	ref Database database() { return storage.database; }

	/// True if pull is open and has the same commits as when it was read.
	bool isCurrent(Pull pull)
	{
		Nullable!Pull current = find(pull.repository, pull.number);
		return current.isNull == false && current.get.id == pull.id && current.get.state == PullState.open &&
			current.get.head == pull.head;
	}

	/// Add to what happened. Its ID.
	long addEvent(long id, Nullable!long author, PullEvent.Kind kind, string body, string commit = null,
		long thread = 0)
	{
		database.execute("INSERT INTO pull_events (pull, author, created, kind, body, revision, thread) "~
			"VALUES (?, ?, ?, ?, ?, ?, ?)", id, author, Clock.currTime.toUnixTime, kind.to!string, column(body),
			commit, thread ? nullable(thread) : Nullable!long());
		return database.lastInsertRowid;
	}

	/// Pull requests matching the end of a query.
	Pull[] select(Args...)(string condition, Args args)
	{
		Pull[] pulls;
		foreach (Row row; database.execute("SELECT pulls.id, repositories.name, number, author, accounts.name, "~
			"pulls.created, state, title, description, sources.name, source_branch, branch, base, head "~
			"FROM pulls JOIN repositories ON repositories.id = pulls.repository "~
			"LEFT JOIN repositories sources ON sources.id = pulls.source "~
			"LEFT JOIN accounts ON accounts.id = pulls.author " ~ condition, args))
			pulls ~= Pull(row.peek!long(0), row.peek!string(1), row.peek!long(2), row.peek!long(3),
				row.peek!string(4), toTime(row.peek!long(5)), row.peek!string(6).to!PullState,
				row.peek!string(7), row.peek!string(8), row.peek!string(9), row.peek!string(10),
				row.peek!string(11), ObjectId.parse(row.peek!string(12)), ObjectId.parse(row.peek!string(13)));
		return pulls;
	}
}

/// Text to keep in the database, where null strings become NULL.
private string column(string text)
{
	return text ? text : "";
}

/// Time from the database.
private SysTime toTime(long seconds)
{
	import std.datetime.timezone : UTC;
	return SysTime.fromUnixTime(seconds, UTC());
}

unittest
{
	import core.thread : Thread;
	import core.time : msecs;
	import std.algorithm.searching : canFind;
	import tharsis.accounts : Access, AccountName;
	import tharsis.password : Password;

	Storage storage = new Storage(":memory:");
	scope(exit) storage.close();
	AccountStore accounts = new AccountStore(storage);
	Password password = Password.parse("password1").get;
	Account alice = accounts.create(AccountName.parse("alice").get, password, false).get;
	Account bob = accounts.create(AccountName.parse("bob").get, password, false).get;
	accounts.addRepository("alice/a", true);
	accounts.addRepository("bob/a", true, "alice/a");
	PullStore pulls = new PullStore(storage, accounts);
	ObjectId one = ObjectId.parse("0123456789012345678901234567890123456789");
	ObjectId two = ObjectId.parse("abcdefabcdefabcdefabcdefabcdefabcdefabcd");

	Pull pull;
	pull.repository = "alice/a";
	pull.authorId = bob.id;
	pull.title = "Title";
	pull.source = "bob/a";
	pull.sourceBranch = "topic";
	pull.branch = "main";
	pull.base = one;
	pull.head = two;
	assert(pulls.reserve("alice/a") == 1);
	pull.number = pulls.reserve("alice/a");
	assert(pull.number == 2 && pulls.reserve("bob/a") == 1);
	assert(pulls.add(pull));
	pull.number = pulls.reserve("alice/a");
	assert(pulls.add(pull) == false);
	pull.sourceBranch = "other";
	assert(pulls.add(pull));
	assert(pulls.find("alice/a", 1).isNull && pulls.find("bob/a", 2).isNull);
	Pull found = pulls.find("alice/a", 2).get;
	assert(found.author == "bob" && found.source == "bob/a" && found.head == two);
	assert(pulls.list("alice/a", true, 10, 0).length == 2 && pulls.list("alice/a", true, 10, 1)[0] == found);
	assert(pulls.count("alice/a", true) == 2 && pulls.count("alice/a", false) == 0);
	foreach (string name; ["alice/a", "bob/a"])
		assert(pulls.affectedBy(name).length == 2);

	// States
	assert(pulls.change(found, PullState.open, PullState.closed, nullable(alice.id)));
	assert(pulls.change(found, PullState.open, PullState.closed, nullable(alice.id)) == false);
	assert(pulls.count("alice/a", false) == 1 && pulls.affectedBy("bob/a").length == 1);
	pull = found;
	pull.id = 0;
	pull.number = pulls.reserve("alice/a");
	assert(pulls.add(pull));
	assert(pulls.change(found, PullState.closed, PullState.open, nullable(bob.id)) == false);
	pull = pulls.find("alice/a", pull.number).get;
	assert(pulls.change(pull, PullState.open, PullState.merged, Nullable!long()));
	assert(pulls.change(found, PullState.closed, PullState.open, nullable(bob.id)));

	// Branches
	pulls.renameBranch("alice/a", "main", "trunk");
	pulls.renameBranch("alice/a", "topic", "wrong");
	pulls.renameBranch("bob/a", "topic", "feature");
	Pull renamed = pulls.find("alice/a", 2).get;
	assert(renamed.branch == "trunk" && renamed.sourceBranch == "feature");
	renamed = pulls.find("alice/a", pull.number).get;
	assert(renamed.branch == "main" && renamed.sourceBranch == "topic");
	pulls.renameBranch("alice/a", "trunk", "main");
	pulls.renameBranch("bob/a", "feature", "topic");

	// Events
	assert(pulls.comment(found.id, bob.id, Remark.parse("Hi").get) > 0);
	pulls.move(found, two, two);
	pulls.move(found, two, one);
	pulls.edit(found.id, Title.parse("New").get, Remark.parse("Text").get);
	found = pulls.find("alice/a", 2).get;
	assert(found.title == "New" && found.description == "Text" && found.base == two && found.head == one);
	PullEvent[] events = pulls.events(found.id);
	assert(events.length == 4);
	assert(events[0].kind == PullEvent.Kind.closed && events[0].author == "alice");
	assert(events[2].kind == PullEvent.Kind.comment && events[2].body == "Hi");
	assert(events[3].kind == PullEvent.Kind.updated && events[3].author is null);
	assert(events[3].commit.get == one && events[3].authorId == 0 && events[2].commit.isNull);

	// Lines
	Remark remark = Remark.parse("Why").get;
	Place place = Place(Side.after, two, "caf\xe9", 3);
	assert(pulls.comment(found, place, "x", bob.id, remark) == 0);
	place.commit = one;
	long first = pulls.comment(found, place, "x", bob.id, remark);
	assert(first && pulls.comment(found, place, "y", alice.id, remark) > first);
	place.side = Side.before;
	assert(pulls.comment(found, place, "x", bob.id, remark) == 0);
	place.commit = two;
	assert(pulls.comment(found, place, "z", bob.id, remark));
	PullThread[] threads = pulls.threads(found.id);
	assert(threads.length == 2 && threads[0].excerpt == "x" && threads[1] == PullThread(threads[1].id, place, "z"));
	assert(threads[0].place == Place(Side.after, one, "caf\xe9", 3));
	assert(pulls.reply(found.id, threads[1].id, bob.id, remark));
	assert(pulls.reply(found.id, threads[1].id + 1, bob.id, remark) == 0);
	assert(pulls.reply(found.id + 1, threads[1].id, bob.id, remark) == 0);
	place = Place(Side.before, one, "b", 9);
	pulls.moveThread(threads[1].id, place);
	assert(pulls.threads(found.id)[1].place == place);
	events = pulls.events(found.id)[4 .. $];
	assert(events.length == 4 && events[0].thread == threads[0].id && events[1].thread == threads[0].id);
	assert(events[3].thread == threads[1].id && events[3].body == "Why" && events[3].authorId == bob.id);

	// Commits
	ObjectId three = ObjectId.parse("1111111111111111111111111111111111111111");
	ObjectId four = ObjectId.parse("2222222222222222222222222222222222222222");
	assert(pulls.mentioned("alice/a") == [one, two] && pulls.mentioned("bob/a").length == 0);
	pulls.moveThread(threads[0].id, Place(Side.after, three, "a", 1));
	pulls.move(found, two, four);
	pulls.move(found, two, one);
	assert(pulls.mentioned("alice/a") == [one, three, four, two]);

	// Reviews
	pull = found;
	pull.head = two;
	assert(pulls.review(pull, alice.id, true, Remark()) == 0);
	assert(pulls.review(found, alice.id, true, Remark()) && pulls.review(found, bob.id, false, remark));
	events = pulls.events(found.id)[9 .. $];
	assert(events.length == 2 && events[0].kind == PullEvent.Kind.approved && events[0].commit.get == one);
	assert(events[1].kind == PullEvent.Kind.rejected && events[1].body == "Why");

	// Merging
	bool worked;
	bool work(bool result) { worked = true; return result; }
	pull = found;
	pull.head = two;
	assert(pulls.merge(pull, alice.id, two, () => work(true)) == false && worked == false);
	assert(pulls.merge(found, alice.id, two, () => work(false)) == false && worked);
	assert(pulls.find("alice/a", 2).get.state == PullState.open);
	// Another thread notices the merge before it is written down
	bool noticed;
	Thread other = new Thread(()
	{
		noticed = pulls.change(found, PullState.open, PullState.merged, Nullable!long());
	});
	assert(pulls.merge(found, alice.id, two, ()
	{
		other.start();
		Thread.sleep(30.msecs);
		return work(true);
	}));
	other.join();
	assert(noticed == false);
	worked = false;
	assert(pulls.merge(found, alice.id, two, () => work(true)) == false && worked == false);
	events = pulls.events(found.id)[11 .. $];
	assert(events.length == 1 && events[0].kind == PullEvent.Kind.merged);
	assert(events[0].author == "alice" && events[0].commit.get == two);
	assert(pulls.review(found, alice.id, true, remark) == 0);

	// Waiting for a review
	Account admin = accounts.create(AccountName.parse("root").get, password, true).get;
	Account carol = accounts.create(AccountName.parse("carol").get, password, false).get;
	accounts.setAccess("alice/a", true, [carol.id: Access.read]);
	pull = found;
	pull.sourceBranch = "waiting";
	pull.number = pulls.reserve("alice/a");
	assert(pulls.add(pull));
	pull = pulls.find("alice/a", pull.number).get;
	bool waits(Account account)
	{
		foreach (ref Pull other; pulls.waitingFor(account))
			if (other.id == pull.id)
				return true;
		return false;
	}
	assert(pulls.openBy(bob.id)[0] == pull && pulls.openBy(alice.id).length == 0);
	assert(waits(alice) && waits(bob) == false && waits(carol) == false && waits(admin) == false);
	accounts.setAccess("alice/a", true, [carol.id: Access.write]);
	pulls.comment(pull.id, alice.id, remark);
	assert(waits(alice) && waits(carol));
	pulls.review(pull, alice.id, true, Remark());
	assert(waits(alice) == false && waits(carol));
	pulls.move(pull, pull.base, four);
	pull = pulls.find("alice/a", pull.number).get;
	assert(waits(alice));
	pulls.review(pull, alice.id, false, remark);
	assert(waits(alice) == false && waits(carol));
	pulls.change(pull, PullState.open, PullState.closed, nullable(alice.id));
	assert(waits(carol) == false && pulls.openBy(bob.id).canFind(pull) == false);

	// What they are about can go away
	accounts.renameRepository("alice/a", "alice/b");
	accounts.removeRepository("bob/a");
	accounts.remove(bob.id);
	found = pulls.find("alice/b", 2).get;
	assert(found.source is null && found.author is null);
	assert(pulls.events(found.id)[2].author is null);
	accounts.addRepository("alice/b", true);
	assert(pulls.find("alice/b", 2).isNull && pulls.reserve("alice/b") == 1);
	foreach (string table; ["pulls", "pull_events", "pull_threads"])
		assert(database(storage, table) == 0);
}

version (unittest) private long database(Storage storage, string table)
{
	return storage.database.execute("SELECT count(*) FROM " ~ table).oneValue!long;
}
