/// Password hashing and random tokens, using OpenSSL.
module tharsis.password;

import std.base64 : Base64, Base64Exception;
import std.conv : ConvException, text, to;
import std.typecons : Nullable, nullable;

/// Password acceptable for an account.
struct Password
{
	/// Fewest bytes accepted.
	enum LENGTH_MIN = 8;
	/// Most bytes accepted.
	enum LENGTH_MAX = 1024;

	private string value;

	/// Password from text, or null if it is too short or long.
	static Nullable!Password parse(string text)
	{
		if (text.length < LENGTH_MIN || text.length > LENGTH_MAX)
			return Nullable!Password();
		return nullable(Password(text));
	}

	/// Salted hash to store, as "scrypt$log2(N)$r$p$salt$key".
	string hash() const
	{
		// From the OWASP password storage recommendations, takes 32 MiB
		enum LOG_N = 15, R = 8, P = 3;
		ubyte[16] salt = randomBytes!16;
		return text("scrypt$", LOG_N, "$", R, "$", P, "$", Base64.encode(salt), "$",
			Base64.encode(derive(value, salt, LOG_N, R, P)));
	}
}

/// True if password is the one hash was made from.
bool verifyPassword(string password, string hash)
{
	import std.array : split;
	string[] fields = hash.split('$');
	if (fields.length != 6 || fields[0] != "scrypt")
		throw new Exception("Unknown password hash format");
	ubyte[] expected = Base64.decode(fields[5]);
	ubyte[32] key = derive(password, Base64.decode(fields[4]),
		fields[1].to!uint, fields[2].to!uint, fields[3].to!uint);
	return expected.length == key.length &&
		CRYPTO_memcmp(expected.ptr, key.ptr, key.length) == 0;
}

/// Unpredictable bytes.
ubyte[length] randomBytes(size_t length)()
{
	ubyte[length] bytes;
	if (RAND_bytes(bytes.ptr, length) != 1)
		throw new Exception("No random numbers available");
	return bytes;
}

private:

/// Key for password using scrypt.
ubyte[32] derive(string password, const(ubyte)[] salt, uint logN, uint r, uint p)
{
	enum MEMORY_MAX = 256 * 1024 * 1024;
	ubyte[32] key;
	if (EVP_PBE_scrypt(password.ptr, password.length, salt.ptr, salt.length,
		1UL << logN, r, p, MEMORY_MAX, key.ptr, key.length) != 1)
		throw new Exception("Cannot hash password");
	return key;
}

extern (C) nothrow @nogc
{
	int EVP_PBE_scrypt(const(char)* pass, size_t passlen, const(ubyte)* salt, size_t saltlen,
		ulong N, ulong r, ulong p, ulong maxmem, ubyte* key, size_t keylen);
	int RAND_bytes(ubyte* buf, int num);
	int CRYPTO_memcmp(const(void)* a, const(void)* b, size_t len);
}

unittest
{
	import std.digest : toHexString, LetterCase;
	import std.string : representation;

	// RFC 7914 section 12, cut to 32 bytes
	assert(derive("password", "NaCl".representation, 10, 8, 16).toHexString!(LetterCase.lower) ==
		"fdbabe1c9d3472007856e7190d01e9fe7c6ad7cbc8237830e77376634b373162");

	assert(Password.parse("1234567").isNull);
	assert(Password.parse(new string(1025)).isNull);
	string hash = Password.parse("correct horse").get.hash();
	assert(hash != Password.parse("correct horse").get.hash());
	assert(verifyPassword("correct horse", hash));
	assert(verifyPassword("correct horsE", hash) == false);
	assert(verifyPassword("", hash) == false);
}
