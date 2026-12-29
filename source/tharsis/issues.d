/// Issues of repositories and what was said about them.
module tharsis.issues;

import std.conv : to;
import std.datetime.systime : Clock, SysTime;
import std.typecons : Nullable, nullable;
import d2sqlite3 : Database, Row;
import tharsis.accounts : Account, AccountStore;
import tharsis.database : column, Storage, toTime;
import tharsis.pulls : Remark, Title;

/// What became of an issue.
enum IssueState { open, closed }

/// Something to do in a repository, or to talk about.
struct Issue
{
	/// Unique among all repositories.
	long id;
	/// Full name of the repository it is about.
	string repository;
	/// Unique in that repository.
	long number;
	/// Account that made it. Has no name once deleted.
	long authorId;
	string author;
	SysTime created;
	IssueState state;
	string title;
	/// Markdown, can be empty.
	string description;
}

/// Something that happened to an issue.
struct IssueEvent
{
	enum Kind { comment, closed, reopened }
	long id;
	Kind kind;
	/// Account that did it, or null once deleted.
	string author;
	SysTime created;
	/// Markdown of a comment.
	string body;
}

/// Issues in the database. Safe to use from several threads.
final class IssueStore
{
	/// Keep issues in storage, next to accounts.
	this(Storage storage, AccountStore accounts)
	{
		this.storage = storage;
		this.accounts = accounts;
	}

	/// Add an open issue by an account. Its number.
	long add(string repository, Title title, Remark description, long author)
	{
		long number;
		storage.transact(()
		{
			long id = accounts.knownRepository(repository);
			database.execute("UPDATE repositories SET last_issue = last_issue + 1 WHERE id = ?", id);
			number = database.execute("SELECT last_issue FROM repositories WHERE id = ?", id).oneValue!long;
			database.execute("INSERT INTO issues (repository, number, author, created, state, title, description) "~
				"VALUES (?, ?, ?, ?, ?, ?, ?)", id, number, author,
				Clock.currTime.toUnixTime, IssueState.open.to!string, title.toString(),
				column(description.toString()));
		});
		return number;
	}

	/// Issue of a repository, or null if there is none.
	Nullable!Issue find(string repository, long number)
	{
		Issue[] found = select("WHERE repositories.name = ? AND number = ?", repository, number);
		return found.length ? nullable(found[0]) : Nullable!Issue();
	}

	/// Issues of a repository in a state, newest first.
	Issue[] list(string repository, IssueState state, size_t count, size_t skip)
	{
		return select("WHERE repositories.name = ? AND state = ? ORDER BY number DESC LIMIT ? OFFSET ?",
			repository, state.to!string, count, skip);
	}

	/// Count the issues of a repository in a state.
	size_t count(string repository, IssueState state)
	{
		synchronized (storage)
			return database.execute("SELECT count(*) FROM issues WHERE state = ? AND repository = "~
				"(SELECT id FROM repositories WHERE name = ?)", state.to!string, repository).oneValue!size_t;
	}

	/// Open issues that an account made, or of repositories that it owns or was allowed to
	/// push to, newest first. Leaves out repositories that do not keep track of issues.
	/// NOTE: Admins can push to all others too, which does not count here.
	Issue[] openFor(ref const Account account)
	{
		return select("WHERE state = 'open' AND has_issues AND (issues.author = ?1 "~
			"OR substr(repositories.name, 1, length(?2)) = ?2 OR EXISTS (SELECT 1 FROM members "~
			"WHERE members.repository = issues.repository AND account = ?1 AND can_write)) "~
			"ORDER BY issues.id DESC", account.id, account.name ~ "/");
	}

	/// What happened to an issue, oldest first.
	IssueEvent[] events(long id)
	{
		IssueEvent[] events;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT issue_events.id, kind, accounts.name, issue_events.created, "~
				"body FROM issue_events LEFT JOIN accounts ON accounts.id = issue_events.author "~
				"WHERE issue = ? ORDER BY issue_events.id", id))
				events ~= IssueEvent(row.peek!long(0), row.peek!string(1).to!(IssueEvent.Kind),
					row.peek!string(2), toTime(row.peek!long(3)), row.peek!string(4));
		return events;
	}

	/// Add a comment. Its ID.
	long comment(long id, long author, Remark remark)
	{
		synchronized (storage)
			return addEvent(id, author, IssueEvent.Kind.comment, remark.toString());
	}

	/// Close an issue, or open it again, after adding remark as a comment unless it is empty.
	/// False without adding it if the issue is in that state already.
	bool change(long id, IssueState to, long author, Remark remark)
	{
		bool changed;
		storage.transact(()
		{
			string state = to.to!string;
			database.execute("UPDATE issues SET state = ?1 WHERE id = ?2 AND state != ?1", state, id);
			if (database.changes == 0)
				return;
			if (remark.isEmpty == false)
				addEvent(id, author, IssueEvent.Kind.comment, remark.toString());
			final switch (to)
			{
			case IssueState.open:   addEvent(id, author, IssueEvent.Kind.reopened, null); break;
			case IssueState.closed: addEvent(id, author, IssueEvent.Kind.closed, null);   break;
			}
			changed = true;
		});
		return changed;
	}

	/// Change what it says.
	void edit(long id, Title title, Remark description)
	{
		synchronized (storage)
			database.execute("UPDATE issues SET title = ?, description = ? WHERE id = ?",
				title.toString(), column(description.toString()), id);
	}

private:
	Storage storage;
	AccountStore accounts;

	/// Database, which has to be synchronized on.
	ref Database database() { return storage.database; }

	/// Add to what happened. Its ID.
	long addEvent(long id, long author, IssueEvent.Kind kind, string body)
	{
		database.execute("INSERT INTO issue_events (issue, author, created, kind, body) VALUES (?, ?, ?, ?, ?)",
			id, author, Clock.currTime.toUnixTime, kind.to!string, column(body));
		return database.lastInsertRowid;
	}

	/// Issues matching the end of a query.
	Issue[] select(Args...)(string condition, Args args)
	{
		Issue[] issues;
		synchronized (storage)
			foreach (Row row; database.execute("SELECT issues.id, repositories.name, number, author, accounts.name, "~
				"issues.created, state, title, description "~
				"FROM issues JOIN repositories ON repositories.id = issues.repository "~
				"LEFT JOIN accounts ON accounts.id = issues.author " ~ condition, args))
				issues ~= Issue(row.peek!long(0), row.peek!string(1), row.peek!long(2), row.peek!long(3),
					row.peek!string(4), toTime(row.peek!long(5)), row.peek!string(6).to!IssueState,
					row.peek!string(7), row.peek!string(8));
		return issues;
	}
}
unittest
{
	import tharsis.accounts : Access, AccountName;
	import tharsis.password : Password;
	import tharsis.pulls : PullStore;

	Storage storage = new Storage(":memory:");
	scope(exit) storage.close();
	AccountStore accounts = new AccountStore(storage);
	Password password = Password.parse("password1").get;
	Account alice = accounts.create(AccountName.parse("alice").get, password, false).get;
	Account bob = accounts.create(AccountName.parse("bob").get, password, false).get;
	Account carol = accounts.create(AccountName.parse("carol").get, password, false).get;
	accounts.addRepository("alice/a", true);
	accounts.addRepository("bob/a", true);
	IssueStore issues = new IssueStore(storage, accounts);
	PullStore pulls = new PullStore(storage, accounts);
	Title title = Title.parse("Title").get;
	Remark remark = Remark.parse("*Hi*").get;

	// Pull requests and each repository count on their own
	assert(issues.add("alice/a", title, remark, bob.id) == 1);
	assert(pulls.reserve("alice/a") == 1);
	assert(issues.add("alice/a", title, Remark(), alice.id) == 2);
	assert(issues.add("bob/a", title, Remark(), alice.id) == 1);
	Issue first = issues.find("alice/a", 1).get;
	assert(first.repository == "alice/a" && first.author == "bob" && first.authorId == bob.id);
	assert(first.title == "Title" && first.description == "*Hi*" && first.state == IssueState.open);
	assert(issues.find("alice/a", 3).isNull && issues.find("alice/b", 1).isNull);
	assert(issues.list("alice/a", IssueState.open, 10, 0).length == 2);
	assert(issues.list("alice/a", IssueState.open, 10, 1) == [first]);
	assert(issues.count("alice/a", IssueState.open) == 2 && issues.count("alice/a", IssueState.closed) == 0);

	// Events
	assert(issues.comment(first.id, alice.id, remark) > 0);
	assert(issues.change(first.id, IssueState.open, alice.id, remark) == false);
	assert(issues.change(first.id, IssueState.closed, alice.id, remark));
	assert(issues.change(first.id, IssueState.closed, alice.id, remark) == false);
	assert(issues.count("alice/a", IssueState.closed) == 1);
	assert(issues.change(first.id, IssueState.open, bob.id, Remark()));
	IssueEvent[] events = issues.events(first.id);
	assert(events.length == 4);
	assert(events[0].kind == IssueEvent.Kind.comment && events[0].author == "alice" && events[0].body == "*Hi*");
	assert(events[1].kind == IssueEvent.Kind.comment && events[2].kind == IssueEvent.Kind.closed);
	assert(events[3].kind == IssueEvent.Kind.reopened && events[3].author == "bob" && events[3].body == "");
	issues.edit(first.id, Title.parse("New").get, Remark());
	first = issues.find("alice/a", 1).get;
	assert(first.title == "New" && first.description == "");

	// Whom they are for
	size_t[] counts()
	{
		return [issues.openFor(alice).length, issues.openFor(bob).length, issues.openFor(carol).length];
	}
	assert(counts() == [3, 2, 0]);
	accounts.setAccess("alice/a", true, [carol.id: Access.read]);
	assert(counts() == [3, 2, 0]);
	accounts.setAccess("alice/a", true, [carol.id: Access.write]);
	assert(counts() == [3, 2, 2]);
	accounts.setIssues("alice/a", false);
	assert(counts() == [1, 1, 0]);
	accounts.setIssues("alice/a", true);
	assert(counts() == [3, 2, 2]);
	issues.change(first.id, IssueState.closed, alice.id, Remark());
	assert(counts() == [2, 1, 1]);

	// What they are about can go away
	accounts.renameRepository("alice/a", "alice/b");
	accounts.remove(bob.id);
	first = issues.find("alice/b", 1).get;
	assert(first.author is null && issues.events(first.id)[3].author is null);
	accounts.addRepository("alice/b", true);
	assert(issues.find("alice/b", 1).isNull && issues.add("alice/b", title, remark, alice.id) == 1);
	accounts.removeRepository("alice/b");
	foreach (string table; ["issues", "issue_events"])
		assert(storage.database.execute("SELECT count(*) FROM " ~ table).oneValue!long == 0);
}
