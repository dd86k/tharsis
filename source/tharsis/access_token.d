/// Access tokens, for programs to log in with instead of a password.
module tharsis.access_token;

import std.typecons : Nullable, nullable;

/// Secret that stands for an account.
struct AccessToken
{
	/// What all start with, for people and secret scanners to recognize them.
	enum string PREFIX = "tharsis_";
	/// Random bytes in one.
	private enum size_t SIZE = 20;

	private string secret;

	/// New token nobody can guess.
	static AccessToken create()
	{
		import std.digest : LetterCase, toHexString;
		import tharsis.password : randomBytes;
		return AccessToken(PREFIX ~ randomBytes!SIZE.toHexString!(LetterCase.lower).idup);
	}

	/// Token from text, or null if it does not look like one.
	static Nullable!AccessToken parse(string text)
	{
		import std.algorithm.searching : startsWith;
		import std.ascii : isDigit;
		if (text.length != PREFIX.length + SIZE * 2 || text.startsWith(PREFIX) == false)
			return Nullable!AccessToken();
		foreach (char c; text[PREFIX.length .. $])
			if (isDigit(c) == false && (c < 'a' || c > 'f'))
				return Nullable!AccessToken();
		return nullable(AccessToken(text));
	}

	///
	string toString() const { return secret; }
}
unittest
{
	import std.array : replicate;

	AccessToken token = AccessToken.create();
	assert(AccessToken.parse(token.toString()).get == token && AccessToken.create() != token);
	string digits = "0f".replicate(20);
	assert(AccessToken.parse("tharsis_" ~ digits).isNull == false);
	foreach (string bad; [null, "password1", "tharsis_", digits, "tharsis_" ~ digits[1 .. $],
		"tharsis_" ~ digits ~ "0", "tharsis_g" ~ digits[1 .. $], "Tharsis_" ~ digits])
		assert(AccessToken.parse(bad).isNull, bad);
}

/// What the owner calls a token.
struct TokenName
{
	/// Longest name, in bytes.
	enum size_t LENGTH_MAX = 100;

	private string line;

	/// Name from text without the spaces around it, or null if it is empty, too long,
	/// or not a single line.
	static Nullable!TokenName parse(string text)
	{
		import tharsis.git : Description;
		Nullable!Description parsed = Description.parse(text);
		if (parsed.isNull)
			return Nullable!TokenName();
		string line = parsed.get.toString();
		return line.length && line.length <= LENGTH_MAX ? nullable(TokenName(line)) : Nullable!TokenName();
	}

	///
	string toString() const { return line; }
}
unittest
{
	assert(TokenName.parse(" Café <b> ").get.toString() == "Café <b>");
	foreach (string bad; [null, " ", "a\nb", "\xe9", new string(101)])
		assert(TokenName.parse(bad).isNull, bad);
}

/// How long a token works.
enum TokenLife { month, quarter, year, forever }

/// Days in life, or 0 if it has no end.
int daysOf(TokenLife life)
{
	final switch (life)
	{
	case TokenLife.month:   return 30;
	case TokenLife.quarter: return 90;
	case TokenLife.year:    return 365;
	case TokenLife.forever: return 0;
	}
}
