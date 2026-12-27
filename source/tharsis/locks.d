/// Locks to use repositories without getting in the way of others.
///
/// Reading takes none, otherwise visitors could hold up the owner. Cleaning up only
/// takes what is spare, and has to give it back once someone else wants it.
/// NOTE: Only works within this process.
module tharsis.locks;

import core.sync.condition : Condition;
import core.sync.mutex : Mutex;
import core.time : Duration, MonoTime, seconds;

/// Ways to use a repository.
enum Use
{
	/// Alongside others, for as long as it takes, like a push.
	share,
	/// Alongside sharing, but one at a time. Has to be short.
	edit,
	/// Alone. Has to be short.
	own,
}

/// Thrown when a repository cannot be used yet.
class RepositoryBusy : Exception
{
	///
	this(string file = __FILE__, size_t line = __LINE__)
	{
		super("This repository is being used, try again in a moment", file, line);
	}
}

/// Locks by full repository name, like "alice/tools". Using one also shares
/// "alice/", which can be owned to keep all repositories of an account unused.
final class RepositoryLocks
{
	/// Create locks that wait up to patience.
	this(Duration patience = 5.seconds)
	{
		this.patience = patience;
		mutex = new Mutex();
		released = new Condition(mutex);
	}

	/// Take all names at once, until released. Wait for short uses to end.
	/// Throws RepositoryBusy if that takes too long, or to own what is shared.
	Hold take(Use use, string[] names...)
	{
		import std.string : indexOf;

		// By name, so that each is claimed once
		Use[string] claims;
		foreach (string name; names)
			claims[name] = use;
		foreach (string name; names)
		{
			string owner = name[0 .. name.indexOf('/') + 1];
			if (owner.length && owner !in claims)
				claims[owner] = Use.share;
		}

		MonoTime limit = MonoTime.currTime + patience;
		synchronized (mutex)
		{
			while (isFree(claims) == false)
			{
				Duration left = limit - MonoTime.currTime;
				if (left <= Duration.zero)
					throw new RepositoryBusy();
				released.wait(left);
			}
			foreach (string name, Use claim; claims)
			{
				State state = states.get(name, State());
				final switch (claim)
				{
				case Use.share: state.shares++;      break;
				case Use.edit:  state.edited = true; break;
				case Use.own:   state.owned = true;  break;
				}
				states[name] = state;
			}
		}
		return new Hold(this, claims, false);
	}

	/// Take name to share or own if nothing is in the way, or null. Call yield when
	/// someone wants it, maybe more than once, on their thread. It has to make the holder
	/// release soon, without waiting for that or using these locks.
	Hold takeSpare(Use use, string name, void delegate() yield)
	in (use != Use.edit)
	{
		import std.string : indexOf;
		Use[string] claims = [name: use];
		string owner = name[0 .. name.indexOf('/') + 1];
		if (owner.length)
			claims[owner] = Use.share;
		synchronized (mutex)
		{
			foreach (string other, Use claim; claims)
			{
				State state = states.get(other, State());
				if (state.yield || state.owned || (claim == Use.own && (state.shares || state.edited)))
					return null;
			}
			foreach (string other, Use claim; claims)
			{
				State state = states.get(other, State());
				state.yield = yield;
				state.spareOwned = claim == Use.own;
				states[other] = state;
			}
		}
		return new Hold(this, claims, true);
	}

private:
	/// How a name is being used
	static struct State
	{
		size_t shares;
		bool edited;
		bool owned;
		/// Asks the one who has it as spare to release it, if any
		void delegate() yield;
		/// True if that one owns it
		bool spareOwned;
	}

	Duration patience;
	Mutex mutex;
	/// Told when something was released
	Condition released;
	/// Names being used
	State[string] states;

	/// True if nothing is in the way of claims. Throws RepositoryBusy if that can
	/// last. Waiting would hold up the server thread, which a push can need to end.
	bool isFree(Use[string] claims)
	{
		bool free = true;
		foreach (string name, Use claim; claims)
		{
			State state = states.get(name, State());
			if (claim == Use.own && state.shares)
				throw new RepositoryBusy();
			if (state.owned || (state.edited && claim != Use.share))
				free = false;
			if (state.yield && (claim == Use.own || state.spareOwned))
			{
				free = false;
				state.yield();
			}
		}
		return free;
	}

	/// Undo claims, which are from takeSpare if spare.
	void release(Use[string] claims, bool spare)
	{
		synchronized (mutex)
		{
			foreach (string name, Use claim; claims)
			{
				State state = states[name];
				if (spare)
				{
					state.yield = null;
					state.spareOwned = false;
				}
				else
					final switch (claim)
					{
					case Use.share: state.shares--;       break;
					case Use.edit:  state.edited = false; break;
					case Use.own:   state.owned = false;  break;
					}
				if (state == State())
					states.remove(name);
				else
					states[name] = state;
			}
			released.notifyAll();
		}
	}
}

/// Repositories taken by someone.
final class Hold
{
	private RepositoryLocks locks;
	private Use[string] claims;
	private bool spare;
	private shared bool over;

	private this(RepositoryLocks locks, Use[string] claims, bool spare)
	{
		this.locks = locks;
		this.claims = claims;
		this.spare = spare;
	}

	/// Let others have them. Any thread can do this, and more than once.
	void release()
	{
		import core.atomic : cas;
		if (cas(&over, false, true))
			locks.release(claims, spare);
	}
}

version (unittest)
{
	import core.sync.semaphore : Semaphore;
	import core.thread : Thread;
	import core.time : msecs;
	import std.exception : assertThrown;
}
unittest
{
	RepositoryLocks locks = new RepositoryLocks(20.msecs);
	Hold push = locks.take(Use.share, "alice/a");
	Hold other = locks.take(Use.share, "alice/a");
	Hold edit = locks.take(Use.edit, "alice/a");
	assertThrown!RepositoryBusy(locks.take(Use.edit, "alice/a"));
	assertThrown!RepositoryBusy(locks.take(Use.own, "alice/a"));
	assertThrown!RepositoryBusy(locks.take(Use.own, "alice/b", "alice/a"));
	assertThrown!RepositoryBusy(locks.take(Use.own, "alice/"));
	locks.take(Use.own, "alice/b").release();
	locks.take(Use.own, "bob/").release();
	edit.release();
	push.release();
	push.release();
	assertThrown!RepositoryBusy(locks.take(Use.own, "alice/a"));
	other.release();

	Hold rename = locks.take(Use.own, "alice/a", "alice/b", "alice/a");
	foreach (Use use; [Use.share, Use.edit, Use.own])
		foreach (string name; ["alice/a", "alice/b"])
			assertThrown!RepositoryBusy(locks.take(use, name));
	rename.release();

	Hold account = locks.take(Use.own, "alice/");
	assertThrown!RepositoryBusy(locks.take(Use.share, "alice/new"));
	account.release();
	assert(locks.states.length == 0);
}
unittest
{
	// Spare ones
	RepositoryLocks locks = new RepositoryLocks(20.msecs);
	size_t asked;
	void ignore() { asked++; }
	foreach (Use use; [Use.share, Use.edit])
	{
		Hold hold = locks.take(use, "alice/a");
		assert(locks.takeSpare(Use.own, "alice/a", &ignore) is null);
		Hold spare = locks.takeSpare(Use.share, "alice/a", &ignore);
		assert(spare && locks.takeSpare(Use.share, "alice/a", &ignore) is null);
		spare.release();
		hold.release();
	}
	foreach (string name; ["alice/a", "alice/"])
	{
		Hold hold = locks.take(Use.own, name);
		foreach (Use use; [Use.share, Use.own])
			assert(locks.takeSpare(use, "alice/a", &ignore) is null);
		hold.release();
	}
	Hold spare = locks.takeSpare(Use.share, "alice/a", &ignore);
	foreach (Use use; [Use.share, Use.edit])
		locks.take(use, "alice/a").release();
	assert(asked == 0);
	foreach (string name; ["alice/a", "alice/"])
	{
		asked = 0;
		assertThrown!RepositoryBusy(locks.take(Use.own, name));
		assert(asked);
	}
	spare.release();
	spare = locks.takeSpare(Use.own, "alice/a", &ignore);
	foreach (Use use; [Use.share, Use.edit, Use.own])
	{
		asked = 0;
		assertThrown!RepositoryBusy(locks.take(use, "alice/a"));
		assert(asked);
	}
	asked = 0;
	locks.take(Use.own, "alice/b").release();
	assert(asked == 0);
	spare.release();
	assert(locks.states.length == 0);

	// Others get them once released
	RepositoryLocks patient = new RepositoryLocks();
	foreach (Use use; [Use.share, Use.own])
	{
		Semaphore wanted = new Semaphore();
		Hold held = patient.takeSpare(use, "alice/a", () => wanted.notify());
		Thread holder = new Thread(() { wanted.wait(); held.release(); });
		holder.start();
		patient.take(Use.own, "alice/a").release();
		holder.join();
	}
	assert(patient.states.length == 0);
}
unittest
{
	// Owning again has to wait until another thread is done
	RepositoryLocks locks = new RepositoryLocks();
	Hold first = locks.take(Use.own, "a");
	MonoTime start = MonoTime.currTime;
	Thread thread = new Thread({ Thread.sleep(30.msecs); first.release(); });
	thread.start();
	Hold second = locks.take(Use.own, "a");
	assert(MonoTime.currTime - start >= 30.msecs);
	second.release();
	thread.join();

	// Opposite orders at once
	__gshared int count;
	count = 0;
	void work(string[] names)
	{
		foreach (size_t i; 0 .. 500)
		{
			Hold hold = locks.take(Use.own, names);
			int before = count;
			Thread.yield();
			count = before + 1;
			hold.release();
		}
	}
	Thread[] threads;
	foreach (size_t i; 0 .. 4)
	{
		threads ~= new Thread(() => work(["u/a", "u/b"])).start();
		threads ~= new Thread(() => work(["u/b", "u/a"])).start();
	}
	foreach (Thread worker; threads)
		worker.join();
	assert(count == 4000);
	assert(locks.states.length == 0);
}
