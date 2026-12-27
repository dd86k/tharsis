/// Keeping open pull requests up to date with their branches.
module tharsis.pull_sync;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import std.typecons : Nullable;
import ddlogger;
import tharsis.discussion : followLines;
import tharsis.finder : RepositoryFinder;
import tharsis.git : ObjectId, Repository;
import tharsis.locks : Hold, RepositoryLocks, Use;
import tharsis.pulls : Pull, PullState, PullStore;

/// Updates pull requests after pushes, one at a time on its own thread.
final class PullSync
{
	///
	this(PullStore pulls, RepositoryFinder finder, RepositoryLocks locks)
	{
		this.pulls = pulls;
		this.finder = finder;
		this.locks = locks;
		mutex = new Mutex();
		requested = new Condition(mutex);
		Thread thread = new Thread(&run);
		thread.isDaemon = true;
		thread.start();
	}

	/// Update pull requests from and to the repository called name, without waiting.
	void request(string name)
	{
		import std.algorithm.searching : canFind;
		synchronized (mutex)
		{
			if (waiting.canFind(name))
				return;
			waiting ~= name;
			requested.notify();
		}
	}

private:
	PullStore pulls;
	RepositoryFinder finder;
	RepositoryLocks locks;
	Mutex mutex;
	/// Told when there is something to do
	Condition requested;
	/// Repositories that changed
	string[] waiting;

	/// Handle requests forever.
	void run()
	{
		while (true)
		{
			string name;
			synchronized (mutex)
			{
				while (waiting.length == 0)
					requested.wait();
				name = waiting[0];
				waiting = waiting[1 .. $];
			}
			try
				foreach (ref Pull pull; pulls.affectedBy(name))
					update(pull);
			catch (Exception ex)
				logWarning("Cannot update the pull requests of %s: %s", name, ex.msg);
		}
	}

	/// Update a pull request, unless that fails.
	void update(Pull pull)
	{
		try
		{
			Hold hold = pull.source ? locks.take(Use.share, pull.repository, pull.source) :
				locks.take(Use.share, pull.repository);
			scope(exit) hold.release();
			// Could be different after waiting
			Nullable!Pull current = pulls.find(pull.repository, pull.number);
			if (current.isNull == false && current.get.state == PullState.open && current.get.source == pull.source)
				updateHeld(current.get);
		}
		catch (Exception ex)
			logWarning("Cannot update pull request %d of %s: %s", pull.number, pull.repository, ex.msg);
	}

	/// Update a pull request whose repositories are held.
	void updateHeld(Pull pull)
	{
		Nullable!Repository repo = finder.byName(pull.repository);
		if (repo.isNull)
			return;
		ObjectId head = pull.head;
		Nullable!Repository source = pull.source ? finder.byName(pull.source) : Nullable!Repository();
		if (source.isNull == false)
		{
			Nullable!ObjectId tip = source.get.branch(pull.sourceBranch);
			if (tip.isNull == false && tip.get != head)
				head = repo.get.fetchPull(source.get, pull.sourceBranch, pull.number);
		}

		Nullable!ObjectId into = repo.get.branch(pull.branch);
		Nullable!ObjectId base = into.isNull ? into : repo.get.mergeBase(head, into.get);
		bool merged = base.isNull == false && base.get == head;
		// Moving the branch back to what was already there merges nothing
		if (merged && isWithin(repo.get, head, pull.base) == false)
			base = pull.base;
		else
			merged = false;
		if (base.isNull)
			base = pull.base;
		if (head != pull.head || base.get != pull.base)
		{
			pulls.move(pull, base.get, head);
			pull.base = base.get;
			pull.head = head;
			followLines(pulls, repo.get, pull);
		}
		if (merged && pulls.change(pull, PullState.open, PullState.merged, Nullable!long()))
			logInfo("Pull request %d of %s was merged", pull.number, pull.repository);
	}

	/// True if commit is in the history of another, or is that one.
	static bool isWithin(ref const Repository repo, ObjectId commit, ObjectId other)
	{
		Nullable!ObjectId base = repo.mergeBase(commit, other);
		return base.isNull == false && base.get == commit;
	}
}
