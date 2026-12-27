/// Joining and removing what pushes leave in repositories, and emptying the trash.
///
/// Objects that nothing uses are set aside first, and removed weeks later. Commits that
/// a pull request mentions stay, as its page links to them.
module tharsis.cleanup;

import core.thread : Thread;
import core.time : days, hours, MonoTime;
import std.datetime.systime : Clock, SysTime;
import std.typecons : Nullable, nullable;
import ddlogger;
import tharsis.chores : Chore, ChoreStopped;
import tharsis.finder : RepositoryFinder;
import tharsis.git : Clutter, Repository;
import tharsis.locks : Hold, RepositoryLocks, Use;
import tharsis.pulls : PullStore;
import tharsis.store : RepositoryStore, Trashed, TRASH_DAYS;

/// Loose objects that make cleaning up worth it.
private enum size_t LOOSE_MAX = 500;
/// Packs that make cleaning up worth it.
private enum size_t PACKS_MAX = 10;
/// Days for which unused objects are kept.
private enum int KEPT_DAYS = 14;
/// Days after which that is worth a cleanup, so that it does not take one every day.
private enum int DUE_DAYS = 21;

/// Cleans up repositories, one at a time on its own thread, and only as long as nobody
/// else needs them.
final class Cleaner
{
	/// Start with the trash of store and all repositories, then look at each once a day.
	this(RepositoryStore store, RepositoryFinder finder, PullStore pulls, RepositoryLocks locks)
	{
		this.store = store;
		this.finder = finder;
		this.pulls = pulls;
		this.locks = locks;
		Thread thread = new Thread(&run);
		thread.isDaemon = true;
		thread.start();
	}

private:
	RepositoryStore store;
	RepositoryFinder finder;
	PullStore pulls;
	RepositoryLocks locks;

	/// Clean up forever.
	void run()
	{
		// When to look at each repository again
		MonoTime[string] next;
		MonoTime trashTime = MonoTime.currTime;
		while (true)
		{
			if (trashTime <= MonoTime.currTime)
			{
				emptyTrash();
				trashTime = MonoTime.currTime + 1.days;
			}
			MonoTime[string] kept;
			try
				foreach (string name; finder.all())
				{
					MonoTime now = MonoTime.currTime;
					MonoTime time = next.get(name, now);
					// Those in use are tried again on the next round
					if (time <= now && visit(name))
						time = now + 1.days;
					kept[name] = time;
				}
			catch (Exception ex)
				logWarning("Cannot look for repositories to clean up: %s", ex.msg);
			next = kept;
			Thread.sleep(1.hours);
		}
	}

	/// Remove repositories that were deleted long ago. Nothing else can use them.
	void emptyTrash()
	{
		try
		{
			SysTime due = Clock.currTime - TRASH_DAYS.days;
			foreach (Trashed old; store.trashed())
			{
				if (old.time > due)
					continue;
				try
				{
					old.remove();
					logInfo("Removed %s for good", old.path);
				}
				catch (Exception ex)
					logWarning("Cannot remove %s: %s", old.path, ex.msg);
			}
		}
		catch (Exception ex)
			logWarning("Cannot empty the trash: %s", ex.msg);
	}

	/// Clean up a repository if it needs that. False if someone else needed it.
	bool visit(string name)
	{
		try
		{
			SysTime now = Clock.currTime;
			Nullable!SysTime due = nullable(now - KEPT_DAYS.days);
			Nullable!Repository repo = finder.byName(name);
			if (repo.isNull)
				return true;
			Clutter clutter = repo.get.clutter(now - DUE_DAYS.days);
			bool full = clutter.loose >= LOOSE_MAX || clutter.packs >= PACKS_MAX;
			if (full == false && clutter.due == false)
				return true;
			if (string reason = repo.get.untidy())
			{
				logWarning("Not cleaning up %s, as %s", name, reason);
				return true;
			}
			if (clutter.due && clean(name, due))
				return true;
			// Joining what is there gets in the way of fewer
			return full && clean(name, Nullable!SysTime()) && clutter.due == false;
		}
		catch (Exception ex)
			logWarning("Cannot clean up %s: %s", name, ex.msg);
		return true;
	}

	/// Clean up a repository, removing what was set aside before due unless null. False
	/// if it is in use, or someone wanted it before the end.
	bool clean(string name, Nullable!SysTime due)
	{
		Chore chore = new Chore();
		// Pushes and pull requests can start to use what is about to be removed
		Hold hold = locks.takeSpare(due.isNull ? Use.share : Use.own, name, &chore.stop);
		if (hold is null)
			return false;
		scope(exit) hold.release();
		// Could be another one by now
		Nullable!Repository repo = finder.byName(name);
		if (repo.isNull)
			return true;
		logInfo("Cleaning up %s%s", name, due.isNull ? "" : ", removing old objects");
		MonoTime start = MonoTime.currTime;
		try
		{
			if (due.isNull == false)
				repo.get.keep(chore, pulls.mentioned(name));
			repo.get.tidy(chore, due);
		}
		catch (ChoreStopped)
		{
			logInfo("Stopped cleaning up %s, as someone needs it", name);
			return false;
		}
		logInfo("Cleaned up %s in %d ms", name, (MonoTime.currTime - start).total!"msecs");
		return true;
	}
}
