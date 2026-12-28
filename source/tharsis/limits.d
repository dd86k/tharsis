/// Limits for visitors without an account, so that one does not keep git busy for all.
///
/// Visitors are told apart by a header of the proxy in front. All connections come from
/// the proxy, and anyone connecting directly could send any header, so there are no
/// limits unless the command line names that header.
module tharsis.limits;

import core.atomic : cas;
import core.time : Duration, hnsecs, minutes, MonoTime, seconds;
import std.conv : text;
import ddhttpd;
import ddlogger;
import tharsis.accounts : AccountStore;
import tharsis.web : identify, Viewer;

/// Pages and git requests for each visitor in a minute, unless told otherwise.
enum uint VISITOR_RATE = 120;
/// Clones each visitor can have running, out of those the server does at once.
private enum size_t CLONES_MAX = 8;
/// Searches each visitor can have running.
private enum size_t SEARCHES_MAX = 2;
/// Files each visitor can have being blamed.
private enum size_t BLAMES_MAX = 2;
/// Archives each visitor can have being downloaded.
private enum size_t ARCHIVES_MAX = 2;

/// Who can search code.
enum SearchAccess
{
	all,
	/// Only when logged in.
	accounts,
	none,
}

/// What visitors can do, and who can search.
struct LimitRules
{
	/// Header in which the proxy gives the address, or empty for no limits.
	string header;
	/// Pages and git requests in a minute.
	uint rate = VISITOR_RATE;
	/// Who can search code.
	SearchAccess search;
}

/// Thrown when a visitor has to wait. The message tells why, for the visitor to read.
/// The reply has a Retry-After header set already.
class VisitorLimited : Exception
{
	///
	this(string message, string file = __FILE__, size_t line = __LINE__)
	{
		super(message, file, line);
	}
}

/// Keeps track of what visitors do. Safe to use from several threads.
final class VisitorLimits
{
	/// Follow rules. accounts is null when browsing a folder.
	this(LimitRules rules, AccountStore accounts)
	{
		this.rules = rules;
		this.accounts = accounts;
		step = 1.minutes / rules.rate;
	}

	/// Who can search code.
	SearchAccess search() const { return rules.search; }

	/// True if viewer can search code.
	bool canSearch(ref const Viewer viewer) const
	{
		final switch (rules.search)
		{
		case SearchAccess.all:      return true;
		case SearchAccess.accounts: return viewer.account.isNull == false;
		case SearchAccess.none:     return false;
		}
	}

	/// Handler that counts what visitors ask for.
	RequestHandler limit(RequestHandler handler)
	{
		return (ref HTTPRequest req)
		{
			if (identify(req, accounts).account.isNull)
				count(req);
			handler(req);
		};
	}

	/// Count a request of a visitor. Throws VisitorLimited if there were too many.
	void count(ref HTTPRequest req)
	{
		string visitor = visitorOf(req);
		if (visitor is null)
			return;
		Duration wait = take(visitor, MonoTime.currTime);
		if (wait == Duration.zero)
			return;
		// Rounded up, as coming back too early is refused again
		long delay = (wait + 1.seconds - 1.hnsecs).total!"seconds";
		refuse(req, delay, text("Visitors can make ", rules.rate, " requests a minute, "~
			"and this address used that up. Try again in ", delay, delay == 1 ? " second." : " seconds."));
	}

	/// Start a clone for a visitor. Throws VisitorLimited if they have too many.
	VisitorSlot takeClone(ref HTTPRequest req) { return take(req, Work.clone); }

	/// Start a search for a visitor. Throws VisitorLimited if they have too many.
	VisitorSlot takeSearch(ref HTTPRequest req) { return take(req, Work.search); }

	/// Start a blame for a visitor. Throws VisitorLimited if they have too many.
	VisitorSlot takeBlame(ref HTTPRequest req) { return take(req, Work.blame); }

	/// Start an archive for a visitor. Throws VisitorLimited if they have too many.
	VisitorSlot takeArchive(ref HTTPRequest req) { return take(req, Work.archive); }

private:
	/// What goes on after a request came in.
	enum Work { clone, search, blame, archive }

	/// What a visitor used up.
	static struct Usage
	{
		/// When all of it is available again
		MonoTime until;
		/// True once it was logged that there was too much
		bool told;
	}

	LimitRules rules;
	AccountStore accounts;
	/// Time for a request to be available again
	Duration step;
	/// By address, of visitors that do not have everything available
	Usage[string] used;
	/// What is running by address, for each kind of work
	size_t[string][Work.max + 1] running;
	/// When used was last looked through for those to forget
	MonoTime swept;
	/// True once a problem with the header was logged
	shared bool warned;

	/// Throw what visitor has to read, after asking them to wait for delay seconds.
	noreturn refuse(ref HTTPRequest req, long delay, string message)
	{
		req.addHeader("Retry-After", text(delay));
		throw new VisitorLimited(accounts ? message ~ " There is no such limit when logged in." : message);
	}

	/// Start some work for a visitor. Throws VisitorLimited if they have too much of it.
	VisitorSlot take(ref HTTPRequest req, Work work)
	{
		string visitor = visitorOf(req);
		if (visitor)
		{
			static immutable size_t[Work.max + 1] MOST = [CLONES_MAX, SEARCHES_MAX, BLAMES_MAX, ARCHIVES_MAX];
			static immutable string[Work.max + 1] NAMES = [" clones", " searches", " blames", " archives"];
			size_t most = MOST[work];
			bool full;
			synchronized (this)
			{
				full = running[work].get(visitor, 0) >= most;
				if (full == false)
					running[work][visitor]++;
			}
			if (full)
				refuse(req, 10, text("Visitors can run ", most, NAMES[work],
					" at once, and this address already does. Try again when one is done."));
		}
		return new VisitorSlot(this, visitor, work);
	}

	/// Use one request. Time to wait if there is none, or else zero.
	Duration take(string visitor, MonoTime now)
	{
		bool first;
		Duration wait;
		synchronized (this)
		{
			if (now - swept >= 1.minutes)
			{
				foreach (string old; used.keys)
					if (used[old].until <= now)
						used.remove(old);
				swept = now;
			}
			Usage usage = used.get(visitor, Usage(now));
			if (usage.until <= now)
				usage = Usage(now);
			wait = usage.until + step - now - 1.minutes;
			if (wait <= Duration.zero)
			{
				wait = Duration.zero;
				usage.until += step;
			}
			else
			{
				first = usage.told == false;
				usage.told = true;
			}
			used[visitor] = usage;
		}
		if (first)
			logInfo("Limiting visitors from %s", visitor);
		return wait;
	}

	/// End some work of a visitor.
	void end(string visitor, Work work)
	{
		synchronized (this)
			if (--running[work][visitor] == 0)
				running[work].remove(visitor);
	}

	/// Address of who sent a request, or null if there are no limits. Those of unknown
	/// address count as one visitor.
	string visitorOf(ref HTTPRequest req)
	{
		if (rules.header.length == 0)
		{
			if (req.header("X-Forwarded-For") && cas(&warned, false, true))
				logWarning("There is a proxy in front, but visitors have no limits without --visitor-header");
			return null;
		}
		string address = parseAddress(req.header(rules.header));
		if (address)
			return address;
		if (cas(&warned, false, true))
			logWarning("Got a request without an address in the %s header, check the proxy", rules.header);
		return "unknown addresses";
	}
}

/// Clone, search, blame, or archive of a visitor, until released.
final class VisitorSlot
{
	private VisitorLimits limits;
	private string visitor;
	private VisitorLimits.Work work;
	private shared bool released;

	private this(VisitorLimits limits, string visitor, VisitorLimits.Work work)
	{
		this.limits = limits;
		this.visitor = visitor;
		this.work = work;
	}

	/// End it. Does nothing if it did already.
	void release()
	{
		if (visitor && cas(&released, false, true))
			limits.end(visitor, work);
	}
}

private:

/// Address in a header, or null if there is none. IPv6 addresses only have the part
/// that is the same for a whole home, as one can use all of the rest.
string parseAddress(string header)
{
	import std.algorithm.searching : startsWith;
	import std.socket : Internet6Address, InternetAddress, SocketException;
	import std.string : lastIndexOf, strip;

	// Proxies add to the end. Whatever is before came from the visitor
	string last = header[header.lastIndexOf(',') + 1 .. $].strip;
	if (last.length == 0)
		return null;
	uint four = InternetAddress.parse(last);
	if (four != InternetAddress.ADDR_NONE)
		// NOTE: InternetAddress.addrToString can share a buffer between threads
		return text(four >> 24, ".", four >> 16 & 0xff, ".", four >> 8 & 0xff, ".", four & 0xff);
	try
	{
		ubyte[16] six = Internet6Address.parse(last);
		static immutable ubyte[12] MAPPED = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff];
		if (six[0 .. 12] == MAPPED)
			return text(six[12], ".", six[13], ".", six[14], ".", six[15]);
		six[8 .. $] = 0;
		return new Internet6Address(six, 0).toAddrString() ~ "/64";
	}
	catch (SocketException)
		return null;
}
unittest
{
	assert(parseAddress("192.0.2.1") == "192.0.2.1");
	assert(parseAddress("192.0.2.9, 10.0.0.1 ,192.0.2.1 ") == "192.0.2.1");
	assert(parseAddress("2001:db8:1:2:3:4:5:6") == "2001:db8:1:2::/64");
	assert(parseAddress("2001:DB8:1:2::1") == "2001:db8:1:2::/64");
	assert(parseAddress("::ffff:192.0.2.1") == "192.0.2.1");
	foreach (string bad; [null, "", " ", "192.0.2.1,", "unknown", "localhost", "192.0.2.1:80", "[2001:db8::1]"])
		assert(parseAddress(bad) is null, bad);
}
unittest
{
	import core.time : msecs;

	VisitorLimits limits = new VisitorLimits(LimitRules("X", 60), null);
	MonoTime now = MonoTime.currTime;
	foreach (size_t i; 0 .. 60)
		assert(limits.take("a", now) == Duration.zero);
	assert(limits.take("a", now) == 1.seconds);
	assert(limits.take("a", now + 400.msecs) == 600.msecs);
	assert(limits.take("b", now) == Duration.zero);
	// One a second from then on
	assert(limits.take("a", now + 1.seconds) == Duration.zero);
	assert(limits.take("a", now + 1.seconds) == 1.seconds);
	// Everything again, but not more
	now += 10.minutes;
	assert(limits.take("b", now) == Duration.zero);
	assert(limits.used.length == 1);
	foreach (size_t i; 0 .. 60)
		assert(limits.take("a", now) == Duration.zero);
	assert(limits.take("a", now) == 1.seconds);
}
