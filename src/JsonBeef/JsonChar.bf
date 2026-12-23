using System;
using FormatCore;
using internal FormatCore;
using internal JsonBeef;

namespace JsonBeef;

/// JSON's own byte classes and stop sets for the reader and the writers. The format-free byte helpers
/// (SWAR tests, UTF-8 validation and decoding, hex digits, code point counting, line location) are
/// FormatCore's `Swar`, `Bytes16`, `Utf8` and `Hex`; JSON's character rules for them are `JsonText`.
internal static class JsonChar
{
	/// Character classes of the bytes that may start a token, for the reader's dispatch.
	public enum ByteClass : uint8
	{
		/// Anything that cannot start a token or be whitespace.
		Other,
		/// Space, tab, LF, CR.
		Space,
		/// `"`
		Quote,
		/// `-` and `0`-`9`
		Number,
		/// `{` `}` `[` `]` `,` `:`
		Punct,
		/// `t` `f` `n`
		Literal,
		/// `/`: a comment with JsonReadConfig.Comments
		Slash
	}

	/// The class of every byte.
	public static ByteClass[256] sByteClass = BuildByteClasses();

	static ByteClass[256] BuildByteClasses()
	{
		ByteClass[256] classes = .();
		classes[(int)' '] = .Space;
		classes[(int)'\t'] = .Space;
		classes[(int)'\n'] = .Space;
		classes[(int)'\r'] = .Space;
		classes[(int)'"'] = .Quote;
		classes[(int)'-'] = .Number;
		for (int c = (int)'0'; c <= (int)'9'; c++)
			classes[c] = .Number;
		classes[(int)'{'] = .Punct;
		classes[(int)'}'] = .Punct;
		classes[(int)'['] = .Punct;
		classes[(int)']'] = .Punct;
		classes[(int)','] = .Punct;
		classes[(int)':'] = .Punct;
		classes[(int)'t'] = .Literal;
		classes[(int)'f'] = .Literal;
		classes[(int)'n'] = .Literal;
		classes[(int)'/'] = .Slash;
		return classes;
	}

	/// @brief Whether `c` is JSON whitespace: space, tab, LF or CR (RFC 8259 §2).
	[Inline]
	public static bool IsSpace(char8 c)
	{
		return c == ' ' || c == '\n' || c == '\r' || c == '\t';
	}

	/// @brief The length of the JSON5 whitespace beyond JSON's at `p` (VT, FF, and the Zs spaces NBSP,
	/// U+1680, U+2000-U+200A, U+202F, U+205F, U+3000, with U+2028, U+2029 and U+FEFF), or 0.
	/// @param p The bytes, valid UTF-8.
	/// @param length How many there are.
	public static int Json5SpaceLength(char8* p, int length)
	{
		if (length <= 0)
			return 0;
		uint8 b = (uint8)p[0];
		if (b == 0x0B || b == 0x0C)
			return 1;
		if (b == 0xC2)
			return (length >= 2 && (uint8)p[1] == 0xA0) ? 2 : 0;
		if (length < 3)
			return 0;
		uint8 b1 = (uint8)p[1];
		uint8 b2 = (uint8)p[2];
		switch (b)
		{
		case 0xE1:
			return (b1 == 0x9A && b2 == 0x80) ? 3 : 0;
		case 0xE2:
			if (b1 == 0x80 && ((b2 >= 0x80 && b2 <= 0x8A) || b2 == 0xA8 || b2 == 0xA9 || b2 == 0xAF))
				return 3;
			return (b1 == 0x81 && b2 == 0x9F) ? 3 : 0;
		case 0xE3:
			return (b1 == 0x80 && b2 == 0x80) ? 3 : 0;
		case 0xEF:
			return (b1 == 0xBB && b2 == 0xBF) ? 3 : 0;
		default:
			return 0;
		}
	}

	/// @brief Whether a line ends at `p`: LF, CR, and in JSON5 U+2028 and U+2029, which end a `//` comment
	/// there.
	/// @param p The bytes, valid UTF-8.
	/// @param length How many there are.
	/// @param json5 Whether the text is JSON5.
	public static bool IsLineEnd(char8* p, int length, bool json5)
	{
		if (length <= 0)
			return false;
		return p[0] == '\n' || p[0] == '\r' ||
			(json5 && length >= 3 && (uint8)p[0] == 0xE2 && (uint8)p[1] == 0x80 && ((uint8)p[2] & 0xFE) == 0xA8);
	}

	[Inline]
	public static bool IsDigit(char8 c)
	{
		return (uint8)c - (uint8)'0' <= 9;
	}

	/// @brief The high bit of each byte that ends a string's plain run: `"`, `\` or a byte below 0x20
	/// (a control character, an error). Bytes ≥ 0x80 are checked by the string scan and pass here.
	[Inline]
	public static uint64 StringStops(uint64 word)
	{
		return Swar.BytesEqual(word, (uint8)'"') | Swar.BytesEqual(word, (uint8)'\\') | Swar.BytesBelowSpace(word);
	}

	/// @brief The index (0-15) of the first byte of `p[0 ..< 16]` that ends a string's plain ASCII run
	/// (`"`, `\`, a control character or a non-ASCII byte), or 16 when there is none: one 16-byte vector
	/// compare (SSE2, no movemask needed until a stop is found).
	[Inline]
	public static int FirstStringStop16(char8* p)
	{
		let bytes = Bytes16.Load(p);
		var mask = (bytes == Bytes16.Splat((uint8)'"')) | (bytes == Bytes16.Splat((uint8)'\\')) | (bytes < Bytes16.Splat((uint8)' '));
		return mask.FirstSet();
	}
}
