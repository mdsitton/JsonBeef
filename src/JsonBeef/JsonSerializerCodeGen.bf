using System;
using System.Collections;
using System.Reflection;
using FormatCore.Mapping;
using internal FormatCore;

namespace JsonBeef;

/// @brief The compile-time half of [JsonObject]: writes the Beef source of a type's JsonRead (straight
/// from the reader's tokens, no document in between) and JsonWrite (to a JsonWriter, and into a JsonNode
/// in place) and hands it to the compiler. Nothing here runs in the finished program; the emitted code
/// calls JsonBind for the per-value work. (XmlBeef's and KdlBeef's generators, with JSON's shapes.)
///
/// Emitted names are fully qualified (the user's file needs no `using JsonBeef`), fields are reached
/// through `this.` and locals start with `_`, so neither clashes with the type's own members. Members
/// are matched by trying the next declared one first, then a switch on the name's length, always by
/// comparing the bytes (no hash-only matching). Enums are generated switches over their case names.
///
/// The planning (value specs, member names, checks) is in JsonSerializerPlan.bf; this file is the entry
/// point and the emission of code from the plans. The driver, the registry lookups, the value specs and
/// the shared emitters (literals, integer bounds, ownership, enum tests, naming) are FormatCore.Mapping's.
public static class JsonSerializerCodeGen
{
	/// The entry FormatCore's MappingDriver puts into every [JsonObject] type: the bodies are mixed in
	/// through it, so their planning runs with the user's project as "current".
	const String cEntry = "JsonGen_";
	/// The generated method of a struct that deletes what it holds (ValueSpec.mRelease).
	const String cRelease = "JsonRelease";

	/// Code being written (FormatCore's CodeWriter): an error leaving a nested value gets its JSON
	/// Pointer through JsonBind.AtMember and AtIndex.
	class Emitter : CodeWriter
	{
		public this()
		{
			mWrapMember.Set("JsonBeef.JsonBind.InMember({0}, {1})");
			mWrapIndex.Set("JsonBeef.JsonBind.InIndex({0}, {1})");
		}

		/// Leaves the member loop at an error: `{ _failed = <reader, with the path added to its error>; break
		/// _Members; }`. The error stays in the reader (`failed` is an expression for it) until the one return
		/// after the loop. The method calls itself for nested objects, and in Debug every error value or
		/// result written into it is a part of its stack frame (21 KB for 38 fields, before).
		public new void Return(StringView indent, StringView failed)
		{
			mCode.AppendF("{}{}\n", indent, Exit(Wrap(failed, .. scope .()), .. scope .()));
		}

		/// The statement for Return, with the path in `failed` already.
		public static void Exit(StringView failed, String code)
		{
			code.AppendF("{{ _failed = {}; break _Members; }}", failed);
		}

		/// Return for a JsonBind call that failed: its error is in the reader.
		public void ReturnBind(StringView indent)
		{
			Return(indent, "_rd");
		}
	}

	/// @brief Emit IJsonSerializable into `type`: the methods' signatures now, their bodies when they
	/// are compiled (Body), when every type is complete, so that a type can hold itself
	/// (`List<Node> children`) without a cycle in the type's initialization.
	/// @param type A class or struct carrying [JsonObject].
	/// @param attribute Its [JsonObject].
	[Comptime]
	public static void Emit(Type type, JsonObjectAttribute attribute)
	{
		bool baseIsObject = !type.IsValueType && type.BaseType != null && type.BaseType != typeof(Object) && type.BaseType.HasCustomAttribute<JsonObjectAttribute>();
		StringView modifier = type.IsValueType ? "" : baseIsObject ? "override " : "virtual ";
		StringView mutable = type.IsValueType ? " mut" : "";
		// The unspecialized pass of a generic type: its comptime methods cannot be evaluated, so stub
		// bodies and no entry (each specialization gets real ones)
		bool open = MappingDriver.IsOpenType(type);

		if (!baseIsObject)
			Compiler.EmitAddInterface(type, typeof(IJsonSerializable));
		if (!open)
			MappingDriver.EmitEntry(type, cEntry, "JsonBeef.JsonSerializerCodeGen.Body", baseIsObject);
		let code = scope String();
		code.AppendF("public {}Result<void, JsonBeef.JsonParseError> JsonRead(JsonBeef.JsonReader _rd, System.ITypedAllocator _alloc = null){}\n{{\n", modifier, mutable);
		AppendBody(code, open, 0, "\treturn .Ok;\n");
		code.AppendF("}}\npublic {}void JsonWrite(JsonBeef.JsonWriter _w)\n{{\n", modifier);
		AppendBody(code, open, 1, "");
		code.AppendF("}}\npublic {}Result<void, JsonBeef.JsonWriteError> JsonWrite(JsonBeef.JsonNode _node)\n{{\n", modifier);
		AppendBody(code, open, 2, "\treturn .Ok;\n");
		code.Append("}\n");
		if (type.IsValueType)
		{
			// A struct has no destructor: what a read made in it is deleted by this, which reads call for the
			// items and values they replace, and the owner of a struct (or of a List of them) calls
			code.AppendF("public void {}()\n{{\n", cRelease);
			AppendBody(code, open, 4, "");
			code.Append("}\n");
		}
		if (attribute.ShowGenerated)
		{
			bool hides = false;
			if (baseIsObject && type.BaseType.GetCustomAttribute<JsonObjectAttribute>() case .Ok(let baseObject))
				hides = baseObject.ShowGenerated;
			code.AppendF("public {}static StringView JsonGeneratedSource\n{{\n\tget\n\t{{\n", hides ? "new " : "");
			AppendBody(code, open, 3, "\t\treturn \"\";\n", "\t\t");
			code.Append("\t}\n}\n");
		}
		Compiler.EmitTypeBody(type, code);
	}

	/// A generated method's body: the entry's part mixed in, or the stub of an open type.
	[Comptime]
	static void AppendBody(String code, bool open, int part, StringView stub, StringView indent = "\t")
	{
		if (open)
			code.Append(stub);
		else
			MappingDriver.AppendBody(code, indent, cEntry, part);
	}

	/// @brief The body of one generated method of `type`, mixed in when the method is compiled, through
	/// the entry in `type` (FormatCore's MappingDriver: lookups then see the user's project).
	/// @param type The [JsonObject] type.
	/// @param part 0: JsonRead(JsonReader), 1: JsonWrite(JsonWriter), 2: JsonWrite(JsonNode), 3: the
	/// JsonGeneratedSource getter (`return "<the code of parts 0-2>";`), 4: JsonRelease (structs).
	/// @param args Unused (the driver's argument text).
	/// @return The code.
	[Comptime]
	public static String Body(Type type, int part, String args = null)
	{
		if (part == 3)
			return SourceReturn(type);
		JsonObjectAttribute attribute = default;
		if (type.GetCustomAttribute<JsonObjectAttribute>() case .Ok(let found))
			attribute = found;
		let ownerName = type.GetFullName(.. scope .());
		let plan = PlanType(type, attribute, ownerName);
		defer delete plan;
		let e = scope Emitter();
		e.mOwner.Set(ownerName);
		switch (part)
		{
		case 0: EmitRead(e, type, plan, attribute);
		case 1: EmitWrite(e, plan, attribute);
		case 4: EmitRelease(e, plan);
		default: EmitWriteNode(e, plan, attribute);
		}
		return new String(e.mCode);
	}

	/// `return "<the generated code of type>";` (for [JsonObject(ShowGenerated = true)]).
	[Comptime]
	static String SourceReturn(Type type)
	{
		let all = scope String();
		for (int part < 3)
		{
			let body = Body(type, part);
			all.Append(body);
			delete body;
		}
		let code = new String("return ");
		Literal.Append(code, all);
		code.Append(';');
		return code;
	}

	/// A struct's JsonRelease: deletes what its fields hold.
	[Comptime]
	static void EmitRelease(Emitter e, TypePlan plan)
	{
		let code = scope String();
		for (let field in plan.mFields)
			Ownership.EmitDeleteOwned(code, "\t", field.mSpec, scope $"this.{field.mField.Name}");
		// (_alloc is what the emitters test; there is no allocator to leave it to)
		if (!code.IsEmpty)
			e.mCode..Append("\tSystem.ITypedAllocator _alloc = null;\n")..Append(code);
	}

	// Reading

	[Comptime]
	static void EmitRead(Emitter e, Type type, TypePlan plan, JsonObjectAttribute attribute)
	{
		let code = e.mCode;
		code.Append("\tif (!JsonBeef.JsonBind.BeginObject(_rd))\n\t\treturn JsonBeef.JsonBind.Fail(_rd);\n");
		bool anyRequired = false;
		for (let field in plan.mFields)
			anyRequired |= field.mRequired;
		if (anyRequired)
			code.Append("\tint _start = _rd.Offset;\n");
		int words = (plan.mSlots + 63) / 64;
		if (words > 0)
			code.AppendF("\tuint64[{}] _seen = default;\n\tint _next = 0;\n", words);
		code.Append("\tJsonBeef.JsonReader _failed = null;\n\t_Members: while (true)\n\t{\n");
		code.Append("\t\tlet _step = JsonBeef.JsonBind.NextMember(_rd);\n\t\tif (_step != .Item)\n\t\t{\n\t\t\tif (_step == .Error)\n\t\t\t\t_failed = _rd;\n\t\t\tbreak;\n\t\t}\n");
		code.Append("\t\tint _f = -1;\n");
		if (plan.mSlots > 0)
			code.Append("\t\tStringView _name = _rd.StringValue;\n\t\tbool _again = false;\n");

		// The slots in order (the discriminator first), each with its names
		let slotNames = scope List<List<StringView>>();
		defer { ClearAndDeleteItems!(slotNames); }
		for (int s < plan.mSlots)
			slotNames.Add(new .());
		if (plan.mDiscriminatorSlot >= 0)
			slotNames[plan.mDiscriminatorSlot].Add(plan.mDiscriminator);
		for (let field in plan.mFields)
		{
			slotNames[field.mSlot].Add(field.mName);
			for (let alias in field.mAliases)
				slotNames[field.mSlot].Add(alias);
		}

		if (plan.mSlots > 0)
		{
			// The next slot's name first (members usually come in the declared order)
			code.Append("\t\tswitch (_next)\n\t\t{\n");
			for (int s < plan.mSlots)
				code.AppendF("\t\tcase {}: if (_name == {}) _f = {};\n", s, Literal.Append(.. scope .(), slotNames[s][0]), s);
			code.Append("\t\tdefault:\n\t\t}\n");
			// Else by length, then the bytes
			let byLength = scope Dictionary<int, String>();
			defer { for (let entry in byLength) delete entry.value; }
			for (int s < plan.mSlots)
			{
				for (let name in slotNames[s])
				{
					if (!byLength.TryGetValue(name.Length, var tests))
					{
						tests = new String();
						byLength[name.Length] = tests;
					}
					else
						tests.Append(" else ");
					tests.AppendF("if (_name == {}) _f = {};", Literal.Append(.. scope .(), name), s);
				}
			}
			let lengths = scope List<int>();
			for (let length in byLength.Keys)
				lengths.Add(length);
			lengths.Sort();
			code.Append("\t\tif (_f < 0)\n\t\t{\n\t\t\tswitch (_name.Length)\n\t\t\t{\n");
			for (let length in lengths)
				code.AppendF("\t\t\tcase {}: {}\n", length, byLength[length]);
			code.Append("\t\t\tdefault:\n\t\t\t}\n\t\t}\n");
			// A second member for a slot
			code.Append("\t\tif (_f >= 0)\n\t\t{\n\t\t\tuint64 _bit = 1UL << (_f & 63);\n\t\t\tif ((_seen[_f >> 6] & _bit) != 0)\n\t\t\t{\n");
			code.Append("\t\t\t\tswitch (JsonBeef.JsonBind.OnDuplicate(_rd))\n\t\t\t\t{\n\t\t\t\tcase .Error: _failed = _rd; break _Members;\n\t\t\t\tcase .Skip: _f = -2;\n\t\t\t\tcase .Read: _again = true;\n\t\t\t\t}\n\t\t\t}\n");
			code.Append("\t\t\tif (_f >= 0)\n\t\t\t{\n\t\t\t\t_seen[_f >> 6] |= _bit;\n\t\t\t\t_next = _f + 1;\n\t\t\t}\n\t\t}\n");
		}
		if (attribute.Strict)
			code.AppendF("\t\tif (_f == -1)\n\t\t\t{}\n", Emitter.Exit("JsonBeef.JsonBind.Keep(_rd, JsonBeef.JsonBind.Unknown(_rd))", .. scope .()));
		code.AppendF("\t\tif (!JsonBeef.JsonBind.Value(_rd))\n\t\t\t{}\n", Emitter.Exit("_rd", .. scope .()));
		code.Append("\t\tswitch (_f)\n\t\t{\n");
		if (plan.mDiscriminatorSlot >= 0)
		{
			code.AppendF("\t\tcase {}:\n\t\t\tif (!JsonBeef.JsonBind.CheckTypeName(_rd, {}, {}))\n\t\t\t\t{}\n",
				plan.mDiscriminatorSlot, Literal.Append(.. scope .(), plan.mDiscriminator), Literal.Append(.. scope .(), plan.mTypeName),
				Emitter.Exit(scope $"JsonBeef.JsonBind.InMember(_rd, {Literal.Append(.. scope .(), plan.mDiscriminator)})", .. scope .()));
		}
		for (let field in plan.mFields)
		{
			code.AppendF("\t\tcase {}:\n", field.mSlot);
			e.mField.Set(field.mField.Name);
			e.mNaming = field.mNaming;
			e.mPath.Add(new .(false, Literal.Append(.. scope .(), field.mName)));
			let target = scope $"this.{field.mField.Name}";
			if (field.mSpec.mKind == .Object)
			{
				// LastWins: the last object as it is, not read into what an earlier one of the name left
				code.Append("\t\t\tif (_again)\n\t\t\t{\n");
				Ownership.EmitDeleteOwned(code, "\t\t\t\t", field.mSpec, target);
				code.AppendF("\t\t\t\t{} = {};\n\t\t\t}}\n", target, field.mSpec.mType.IsValueType ? ".()" : "null");
			}
			EmitReadValue(e, "\t\t\t", field.mSpec, target, scope $"{target} = {{0}};");
			delete e.mPath.PopBack();
		}
		code.AppendF("\t\tdefault:\n\t\t\tif (!JsonBeef.JsonBind.Skip(_rd))\n\t\t\t\t{}\n\t\t}}\n\t}}\n", Emitter.Exit("_rd", .. scope .()));
		code.Append("\tif (_failed != null)\n\t\treturn JsonBeef.JsonBind.Fail(_failed);\n");

		// Required members
		for (let field in plan.mFields)
		{
			if (!field.mRequired)
				continue;
			code.AppendF("\tif ((_seen[{}] & {}UL) == 0)\n\t\treturn JsonBeef.JsonBind.Fail(JsonBeef.JsonBind.Keep(_rd, JsonBeef.JsonBind.Missing(_rd, _start, {})));\n", field.mSlot >> 6, 1UL << (field.mSlot & 63), Literal.Append(.. scope .(), field.mName));
		}
		code.Append("\treturn .Ok;\n");
	}

	/// Reads the value the current token starts into `existing` (a field, kept and filled where it can
	/// be: a String set, an object read into, a List or Dictionary emptied and refilled), or when
	/// `existing` is empty into a new value handed to `assign` (a statement with `{0}` for the value).
	[Comptime]
	static void EmitReadValue(Emitter e, StringView indent, ValueSpec spec, StringView existing, StringView assign)
	{
		let code = e.mCode;
		let typeName = spec.mType.GetFullName(.. scope .());
		let inner = scope $"{indent}\t";
		switch (spec.mKind)
		{
		case .Bool:
			let local = e.Local("b", .. scope .());
			code.AppendF("{}{{\n{}bool {};\n{}if (!JsonBeef.JsonBind.ReadBool(_rd, out {}))\n", indent, inner, local, inner, local);
			e.ReturnBind(scope $"{inner}\t");
			Assign(code, inner, assign, local);
			code.AppendF("{}}}\n", indent);
		case .Integer:
			let local = e.Local("i", .. scope .());
			if (TypeShapes.IsUInt64(spec.mType))
				code.AppendF("{}{{\n{}uint64 {};\n{}if (!JsonBeef.JsonBind.ReadUInt64(_rd, out {}))\n", indent, inner, local, inner, local);
			else
			{
				let min = scope String();
				let max = scope String();
				IntegerBounds.Range(spec.mType, min, max);
				code.AppendF("{}{{\n{}int64 {};\n{}if (!JsonBeef.JsonBind.ReadInteger(_rd, {}, {}, out {}))\n", indent, inner, local, inner, min, max, local);
			}
			e.ReturnBind(scope $"{inner}\t");
			Assign(code, inner, assign, scope $"({typeName}){local}");
			code.AppendF("{}}}\n", indent);
		case .Float:
			let local = e.Local("d", .. scope .());
			bool isFloat = spec.mType == typeof(float);
			code.AppendF("{}{{\n{}{} {};\n{}if (!JsonBeef.JsonBind.{}(_rd, out {}))\n", indent, inner, isFloat ? "float" : "double", local, inner, isFloat ? "ReadFloat" : "ReadDouble", local);
			e.ReturnBind(scope $"{inner}\t");
			Assign(code, inner, assign, local);
			code.AppendF("{}}}\n", indent);
		case .String:
			if (!existing.IsEmpty)
			{
				code.AppendF("{}if (!JsonBeef.JsonBind.ReadString(_rd, ref {}, _alloc))\n", indent, existing);
				e.ReturnBind(inner);
			}
			else
			{
				let local = e.Local("s", .. scope .());
				code.AppendF("{}{{\n{}String {} = null;\n{}if (!JsonBeef.JsonBind.ReadString(_rd, ref {}, _alloc))\n", indent, inner, local, inner, local);
				e.ReturnBind(scope $"{inner}\t");
				Assign(code, inner, assign, local);
				code.AppendF("{}}}\n", indent);
			}
		case .Enum:
			EmitReadEnum(e, indent, spec, assign);
		case .Converter:
			let converterName = spec.mConverter.GetFullName(.. scope .());
			if (!existing.IsEmpty)
			{
				code.AppendF("{}if (JsonBeef.JsonBind.Failed(_rd, {}.Read(_rd, ref {})))\n", indent, converterName, existing);
				e.ReturnBind(inner);
			}
			else
			{
				let local = e.Local("c", .. scope .());
				code.AppendF("{}{{\n{}{} {} = default;\n{}if (JsonBeef.JsonBind.Failed(_rd, {}.Read(_rd, ref {})))\n", indent, inner, typeName, local, inner, converterName, local);
				e.ReturnBind(scope $"{inner}\t");
				Assign(code, inner, assign, local);
				code.AppendF("{}}}\n", indent);
			}
		case .Nullable:
			if (!existing.IsEmpty && spec.NeedsDelete)
			{
				// A struct that holds something: its old value goes first (the new one is always another)
				Ownership.EmitDeleteOwned(code, indent, spec, existing);
				Assign(code, indent, assign, "null");
			}
			code.AppendF("{}if (_rd.TokenType == .Null)\n", indent);
			Assign(code, inner, assign, "null");
			code.AppendF("{}else\n{}{{\n", indent, indent);
			EmitReadValue(e, inner, spec.mItem, "", assign);
			code.AppendF("{}}}\n", indent);
		case .Object:
			EmitReadObject(e, indent, spec, existing, assign);
		case .List:
			EmitReadList(e, indent, spec, existing, assign);
		case .Dictionary:
			EmitReadDictionary(e, indent, spec, existing, assign);
		default:
		}
	}

	/// `assign` with `value` for `{0}`.
	[Comptime]
	static void Assign(String code, StringView indent, StringView assign, StringView value)
	{
		code.Append(indent);
		code.Append(scope String(assign)..Replace("{0}", value));
		code.Append('\n');
	}

	[Comptime]
	static void EmitReadEnum(Emitter e, StringView indent, ValueSpec spec, StringView assign)
	{
		let code = e.mCode;
		let inner = scope $"{indent}\t";
		let typeName = spec.mType.GetFullName(.. scope .());
		let local = e.Local("e", .. scope .());
		let naming = CaseNaming(e);
		if (spec.mEnumNumbers)
		{
			let number = e.Local("i", .. scope .());
			code.AppendF("{}{{\n{}int64 {};\n{}if (!JsonBeef.JsonBind.ReadInteger(_rd, int64.MinValue, int64.MaxValue, out {}))\n", indent, inner, number, inner, number);
			e.ReturnBind(scope $"{inner}\t");
			// (A number the enum's own type cannot hold would wrap, into a case perhaps)
			code.AppendF("{0}{1} {2} = ({1}){3};\n{0}if ((int64){2} != {3} || !(", inner, typeName, local, number);
			EnumEmit.EmitIsCase(code, spec.mType, local);
			code.Append("))\n");
			e.Return(scope $"{inner}\t", scope $"JsonBeef.JsonBind.Keep(_rd, JsonBeef.JsonBind.UnknownNumber(_rd, {Literal.Append(.. scope .(), typeName)}))");
		}
		else
		{
			let text = e.Local("t", .. scope .());
			code.AppendF("{}{{\n{}StringView {};\n{}if (!JsonBeef.JsonBind.ReadText(_rd, out {}))\n", indent, inner, text, inner, text);
			e.ReturnBind(scope $"{inner}\t");
			code.AppendF("{}{} {};\n{}switch ({})\n{}{{\n", inner, typeName, local, inner, text, inner);
			let cases = scope String();
			for (let field in spec.mType.GetFields())
			{
				if (!field.IsEnumCase)
					continue;
				let name = Naming.Apply(field.Name, naming, .. scope .());
				if (!cases.IsEmpty)
					cases.Append(", ");
				cases.Append(name);
				code.AppendF("{}case {}: {} = .{};\n", inner, Literal.Append(.. scope .(), name), local, field.Name);
			}
			code.AppendF("{}default:\n", inner);
			e.Return(scope $"{inner}\t", scope $"JsonBeef.JsonBind.Keep(_rd, JsonBeef.JsonBind.UnknownCase(_rd, {Literal.Append(.. scope .(), cases)}))");
			code.AppendF("{}}}\n", inner);
		}
		Assign(code, inner, assign, local);
		code.AppendF("{}}}\n", indent);
	}

	/// The naming enum cases are written in: that of the [JsonObject] level declaring the field.
	[Comptime]
	static JsonNaming CaseNaming(Emitter e)
	{
		return e.mNaming;
	}

	[Comptime]
	static void EmitReadObject(Emitter e, StringView indent, ValueSpec spec, StringView existing, StringView assign)
	{
		let code = e.mCode;
		let inner = scope $"{indent}\t";
		let typeName = spec.mType.GetFullName(.. scope .());
		if (spec.mType.IsValueType)
		{
			code.AppendF("{}if (!JsonBeef.JsonBind.NotNull(_rd, \"an object\"))\n", indent);
			e.ReturnBind(inner);
			if (!existing.IsEmpty)
			{
				code.AppendF("{}if (JsonBeef.JsonBind.Failed(_rd, {}.JsonRead(_rd, _alloc)))\n", indent, existing);
				e.ReturnBind(inner);
			}
			else
			{
				let local = e.Local("o", .. scope .());
				// (On an error too, so that what it read has an owner)
				code.AppendF("{0}{{\n{1}{2} {3} = .();\n{1}if (JsonBeef.JsonBind.Failed(_rd, {3}.JsonRead(_rd, _alloc)))\n{1}{{\n", indent, inner, typeName, local);
				Assign(code, scope $"{inner}\t", assign, local);
				e.ReturnBind(scope $"{inner}\t");
				code.AppendF("{}}}\n", inner);
				Assign(code, inner, assign, local);
				code.AppendF("{}}}\n", indent);
			}
			return;
		}
		// A class: null, or the object (an existing one read into, unless the type is polymorphic)
		code.AppendF("{}if (_rd.TokenType == .Null)\n{}{{\n", indent, indent);
		if (!existing.IsEmpty)
			code.AppendF("{}if (_alloc == null)\n{}\tdelete {};\n", inner, inner, existing);
		Assign(code, inner, assign, "null");
		code.AppendF("{}}}\n{}else\n{}{{\n", indent, indent, indent);
		if (spec.mPolymorphic)
		{
			let name = e.Local("tn", .. scope .());
			let found = e.Local("fd", .. scope .());
			let discriminator = DiscriminatorOf(spec.mType, .. scope .());
			code.AppendF("{}if (!JsonBeef.JsonBind.BeginObject(_rd))\n", inner);
			e.ReturnBind(scope $"{inner}\t");
			code.AppendF("{}let {} = scope String();\n{}bool {};\n{}if (!JsonBeef.JsonBind.ReadDiscriminator(_rd, {}, {}, out {}))\n", inner, name, inner, found, inner, Literal.Append(.. scope .(), discriminator), name, found);
			e.ReturnBind(scope $"{inner}\t");
			if (!existing.IsEmpty)
				code.AppendF("{0}if (_alloc == null)\n{0}\tdelete {1};\n{0}{1} = null;\n", inner, existing);
			// The subtypes, found now: bodies are planned when their method is compiled (every type is
			// complete), and through the user's entry, so the user's subclasses are visible. (A nested
			// mixin of a JsonBeef method here would make JsonBeef "current" again: bug 1 for subtypes.)
			let wrapped = e.Wrap("{1}", .. scope .());
			let dispatch = TypeDispatch(spec.mType, e.mOwner, e.mField, name, found, scope String(assign), wrapped);
			defer delete dispatch;
			for (let line in dispatch.Split('\n', .RemoveEmptyEntries))
				code.AppendF("{}{}\n", inner, line);
		}
		else if (!existing.IsEmpty)
		{
			code.AppendF("{0}if ({1} == null)\n{0}\t{1} = {2};\n{0}if (JsonBeef.JsonBind.Failed(_rd, {1}.JsonRead(_rd, _alloc)))\n", inner, existing, Ownership.NewExpr(.. scope .(), typeName));
			e.ReturnBind(scope $"{inner}\t");
		}
		else
		{
			// Handed over before it is read, so it is owned even if reading fails
			let local = e.Local("o", .. scope .());
			code.AppendF("{}let {} = {};\n", inner, local, Ownership.NewExpr(.. scope .(), typeName));
			Assign(code, inner, assign, local);
			code.AppendF("{}if (JsonBeef.JsonBind.Failed(_rd, {}.JsonRead(_rd, _alloc)))\n", inner, local);
			e.ReturnBind(scope $"{inner}\t");
		}
		code.AppendF("{}}}\n", indent);
	}

	/// @brief The `switch` that creates and reads the object the current StartObject starts as the type
	/// its discriminator names, among `baseType` and its [JsonObject] subclasses the user's project can
	/// see. Written inline into the generated JsonRead (whose body is planned in the mixin stage).
	/// @param baseType The field's (or item's) class.
	/// @param ownerName The type holding the field, for errors.
	/// @param fieldName The field, for errors.
	/// @param nameLocal The local holding the discriminator's value.
	/// @param foundLocal The local saying whether the object has one.
	/// @param assign The statement that hands the new object over (`{0}` for it).
	/// @param wrap The expression that adds the path to an error (`{1}` for the error).
	/// @return The code.
	[Comptime]
	static String TypeDispatch(Type baseType, String ownerName, String fieldName, String nameLocal, String foundLocal, String assign, String wrap)
	{
		let types = scope List<Type>();
		SubTypes(baseType, types);
		if (types.IsEmpty)
			Fail(ownerName, fieldName, scope $"found no concrete [JsonObject] class for {baseType.GetFullName(.. scope .())}: mark its subclasses [JsonObject]");
		let discriminator = DiscriminatorOf(baseType, .. scope .());
		let seen = scope List<String>();
		defer { ClearAndDeleteItems!(seen); }
		for (let type in types)
		{
			let name = TypeNameOf(type, .. new .());
			for (let other in seen)
			{
				if (other == name)
					Fail(ownerName, fieldName, scope $"two classes {baseType.GetFullName(.. scope .())} can hold have the type name \"{name}\"; give one another TypeName");
			}
			seen.Add(name);
		}
		// The names for messages, sorted (the declaration order the types come in can vary)
		let sorted = scope List<StringView>();
		for (let name in seen)
			sorted.Add(name);
		sorted.Sort(scope (a, b) => a.CompareTo(b));
		let expected = scope String();
		for (let name in sorted)
		{
			if (!expected.IsEmpty)
				expected.Append(", ");
			expected.Append(name);
		}
		let code = new String();
		code.AppendF("switch ({})\n{{\n", nameLocal);
		for (int i < types.Count)
		{
			let typeName = types[i].GetFullName(.. scope .());
			code.AppendF("case {}:\n", Literal.Append(.. scope .(), seen[i]));
			EmitDispatchCase(code, typeName, assign, wrap);
		}
		code.Append("default:\n");
		// No discriminator: the base itself when it can be created
		if (!baseType.IsAbstract)
		{
			code.AppendF("\tif (!{})\n\t{{\n", foundLocal);
			EmitDispatchCase(code, baseType.GetFullName(.. scope .()), assign, wrap, "\t");
			code.Append("\t\tbreak;\n\t}\n");
		}
		code.AppendF("\t{}\n}}\n", Emitter.Exit(scope String(wrap)..Replace("{1}", scope $"JsonBeef.JsonBind.Keep(_rd, JsonBeef.JsonBind.UnknownType(_rd, {Literal.Append(.. scope .(), discriminator)}, {nameLocal}, {Literal.Append(.. scope .(), expected)}))"), .. scope .()));
		return code;
	}

	[Comptime]
	static void EmitDispatchCase(String code, StringView typeName, StringView assign, StringView wrap, StringView extra = "")
	{
		code.AppendF("{0}\t{{\n{0}\t\tlet _po = {1};\n{0}\t\t{2}\n{0}\t\tif (JsonBeef.JsonBind.Failed(_rd, _po.JsonRead(_rd, _alloc)))\n{0}\t\t\t{3}\n{0}\t}}\n",
			extra, Ownership.NewExpr(.. scope .(), typeName), scope String(assign)..Replace("{0}", "_po"), Emitter.Exit(scope String(wrap)..Replace("{1}", "_rd"), .. scope .()));
	}

	[Comptime]
	static void EmitReadList(Emitter e, StringView indent, ValueSpec spec, StringView existing, StringView assign)
	{
		let code = e.mCode;
		let inner = scope $"{indent}\t";
		let typeName = spec.mType.GetFullName(.. scope .());
		code.AppendF("{}if (_rd.TokenType == .Null)\n{}{{\n", indent, indent);
		if (!existing.IsEmpty)
			Ownership.EmitDeleteOwned(code, inner, spec, existing);
		Assign(code, inner, assign, "null");
		code.AppendF("{}}}\n{}else\n{}{{\n{}if (!JsonBeef.JsonBind.BeginArray(_rd))\n", indent, indent, indent, inner);
		e.ReturnBind(scope $"{inner}\t");
		let list = e.Local("l", .. scope .());
		if (!existing.IsEmpty)
		{
			code.AppendF("{0}if ({1} == null)\n{0}\t{1} = {2};\n{0}else\n{0}{{\n", inner, existing, Ownership.NewExpr(.. scope .(), typeName));
			Ownership.EmitClearItems(code, scope $"{inner}\t", spec, existing);
			code.AppendF("{0}\t{1}.Clear();\n{0}}}\n{0}let {2} = {1};\n", inner, existing, list);
		}
		else
		{
			code.AppendF("{}let {} = {};\n", inner, list, Ownership.NewExpr(.. scope .(), typeName));
			Assign(code, inner, assign, list);
		}
		let index = e.Local("n", .. scope .());
		let step = e.Local("st", .. scope .());
		let body = scope $"{inner}\t";
		code.AppendF("{0}int {1} = 0;\n{0}while (true)\n{0}{{\n{2}let {3} = JsonBeef.JsonBind.NextElement(_rd);\n{2}if ({3} != .Item)\n{2}{{\n{2}\tif ({3} == .Error)\n", inner, index, body, step);
		e.ReturnBind(scope $"{body}\t\t");
		code.AppendF("{0}\tbreak;\n{0}}}\n", body);
		e.mPath.Add(new .(true, index));
		EmitReadValue(e, body, spec.mItem, "", scope $"{list}.Add({{0}});");
		delete e.mPath.PopBack();
		code.AppendF("{}{}++;\n{}}}\n{}}}\n", body, index, inner, indent);
	}

	[Comptime]
	static void EmitReadDictionary(Emitter e, StringView indent, ValueSpec spec, StringView existing, StringView assign)
	{
		let code = e.mCode;
		let inner = scope $"{indent}\t";
		let typeName = spec.mType.GetFullName(.. scope .());
		let keyName = spec.mKeyType.GetFullName(.. scope .());
		code.AppendF("{}if (_rd.TokenType == .Null)\n{}{{\n", indent, indent);
		if (!existing.IsEmpty)
			Ownership.EmitDeleteOwned(code, inner, spec, existing);
		Assign(code, inner, assign, "null");
		code.AppendF("{}}}\n{}else\n{}{{\n{}if (!JsonBeef.JsonBind.BeginObject(_rd))\n", indent, indent, indent, inner);
		e.ReturnBind(scope $"{inner}\t");
		let map = e.Local("m", .. scope .());
		if (!existing.IsEmpty)
		{
			code.AppendF("{0}if ({1} == null)\n{0}\t{1} = {2};\n{0}else\n{0}{{\n", inner, existing, Ownership.NewExpr(.. scope .(), typeName));
			Ownership.EmitClearItems(code, scope $"{inner}\t", spec, existing);
			code.AppendF("{0}\t{1}.Clear();\n{0}}}\n{0}let {2} = {1};\n", inner, existing, map);
		}
		else
		{
			code.AppendF("{}let {} = {};\n", inner, map, Ownership.NewExpr(.. scope .(), typeName));
			Assign(code, inner, assign, map);
		}
		let step = e.Local("st", .. scope .());
		let valuePtr = e.Local("vp", .. scope .());
		let keyText = e.Local("kt", .. scope .());
		let body = scope $"{inner}\t";
		code.AppendF("{0}while (true)\n{0}{{\n{1}let {2} = JsonBeef.JsonBind.NextMember(_rd);\n{1}if ({2} != .Item)\n{1}{{\n{1}\tif ({2} == .Error)\n", inner, body, step);
		e.ReturnBind(scope $"{body}\t\t");
		code.AppendF("{0}\tbreak;\n{0}}}\n", body);
		let valueName = spec.mItem.mType.GetFullName(.. scope .());
		code.AppendF("{}{}* {} = null;\n", body, valueName, valuePtr);
		let addedKey = e.Local("kp", .. scope .());
		let addedValue = e.Local("ap", .. scope .());
		if (spec.mKeyKind == .String)
		{
			// The key, added before its value is read (the dictionary owns it if reading fails)
			code.AppendF("{0}String {1};\n{0}if ({2}.TryAddAlt(_rd.StringValue, let {5}, let {6}))\n{0}{{\n{0}\t*{5} = {3};\n{0}\t{1} = *{5};\n{0}\t{4} = {6};\n{0}}}\n{0}else\n{0}{{\n{0}\t{1} = *{5};\n{0}\t{4} = {6};\n",
				body, keyText, map, Ownership.NewExpr(.. scope .(), "String", "_rd.StringValue"), valuePtr, addedKey, addedValue);
		}
		else
		{
			let key = e.Local("k", .. scope .());
			code.AppendF("{}{} {} = default;\n", body, keyName, key);
			if (spec.mKeyKind == .Integer)
			{
				let number = e.Local("i", .. scope .());
				if (TypeShapes.IsUInt64(spec.mKeyType))
					code.AppendF("{}uint64 {};\n{}if (!JsonBeef.JsonBind.KeyUInt64(_rd, out {}))\n", body, number, body, number);
				else
				{
					let min = scope String();
					let max = scope String();
					IntegerBounds.Range(spec.mKeyType, min, max);
					code.AppendF("{}int64 {};\n{}if (!JsonBeef.JsonBind.KeyInteger(_rd, {}, {}, out {}))\n", body, number, body, min, max, number);
				}
				e.ReturnBind(scope $"{body}\t");
				code.AppendF("{}{} = ({}){};\n", body, key, keyName, number);
			}
			else
			{
				let cases = scope String();
				code.AppendF("{}switch (_rd.StringValue)\n{}{{\n", body, body);
				for (let field in spec.mKeyType.GetFields())
				{
					if (!field.IsEnumCase)
						continue;
					let name = Naming.Apply(field.Name, CaseNaming(e), .. scope .());
					if (!cases.IsEmpty)
						cases.Append(", ");
					cases.Append(name);
					code.AppendF("{}case {}: {} = .{};\n", body, Literal.Append(.. scope .(), name), key, field.Name);
				}
				code.AppendF("{}default:\n", body);
				e.Return(scope $"{body}\t", scope $"JsonBeef.JsonBind.Keep(_rd, JsonBeef.JsonBind.BadKey(_rd, {Literal.Append(.. scope .(), scope $"one of: {cases}")}))");
				code.AppendF("{}}}\n", body);
			}
			// The key's text, for the path of an error in its value
			code.AppendF("{0}let {1} = scope String(_rd.StringValue);\n{0}if ({2}.TryAdd({3}, ?, let {5}))\n{0}\t{4} = {5};\n{0}else\n{0}{{\n{0}\t{4} = {5};\n", body, keyText, map, key, valuePtr, addedValue);
		}
		// A repeated key: an error, or skipped, or read over the earlier value
		code.AppendF("{0}\tswitch (JsonBeef.JsonBind.OnDuplicate(_rd))\n{0}\t{{\n{0}\tcase .Error:\n", body);
		e.ReturnBind(scope $"{body}\t\t");
		code.AppendF("{0}\tcase .Skip:\n{0}\t\tif (!JsonBeef.JsonBind.Value(_rd) || !JsonBeef.JsonBind.Skip(_rd))\n", body);
		e.ReturnBind(scope $"{body}\t\t\t");
		code.AppendF("{0}\t\tcontinue;\n{0}\tcase .Read:\n", body);
		Ownership.EmitDeleteOwned(code, scope $"{body}\t\t", spec.mItem, scope $"(*{valuePtr})");
		code.AppendF("{0}\t}}\n{0}}}\n{0}*{1} = default;\n{0}if (!JsonBeef.JsonBind.Value(_rd))\n", body, valuePtr);
		e.ReturnBind(scope $"{body}\t");
		e.mPath.Add(new .(false, keyText));
		EmitReadValue(e, body, spec.mItem, "", scope $"*{valuePtr} = {{0}};");
		delete e.mPath.PopBack();
		code.AppendF("{}}}\n{}}}\n", inner, indent);
	}

	// Writing to a JsonWriter

	[Comptime]
	static void EmitWrite(Emitter e, TypePlan plan, JsonObjectAttribute attribute)
	{
		let code = e.mCode;
		code.Append("\t_w.WriteStartObject();\n");
		if (!plan.mDiscriminator.IsEmpty)
			code.AppendF("\t_w.WritePropertyName({});\n\t_w.WriteString({});\n", Literal.Append(.. scope .(), plan.mDiscriminator), Literal.Append(.. scope .(), plan.mTypeName));
		for (let field in plan.mFields)
		{
			let value = scope $"this.{field.mField.Name}";
			let name = Literal.Append(.. scope .(), field.mName);
			e.mNaming = field.mNaming;
			if (attribute.OmitNulls && field.mSpec.CanBeNull)
			{
				code.AppendF("\tif ({})\n\t{{\n\t\t_w.WritePropertyName({});\n", NotNullExpr(field.mSpec, value, .. scope .()), name);
				EmitWriteValue(e, "\t\t", field.mSpec, value);
				code.Append("\t}\n");
			}
			else
			{
				code.AppendF("\t_w.WritePropertyName({});\n", name);
				EmitWriteValue(e, "\t", field.mSpec, value);
			}
		}
		code.Append("\t_w.WriteEndObject();\n");
	}

	[Comptime]
	static void NotNullExpr(ValueSpec spec, StringView value, String expr)
	{
		if (spec.mKind == .Nullable)
			expr.AppendF("{}.HasValue", value);
		else
			expr.AppendF("{} != null", value);
	}

	/// Writes the value `value` (an expression) through `_w`.
	[Comptime]
	static void EmitWriteValue(Emitter e, StringView indent, ValueSpec spec, StringView value)
	{
		let code = e.mCode;
		let inner = scope $"{indent}\t";
		switch (spec.mKind)
		{
		case .Bool:
			code.AppendF("{}_w.WriteBool({});\n", indent, value);
		case .Integer:
			code.AppendF("{}_w.WriteNumber(({}){});\n", indent, TypeShapes.IsUInt64(spec.mType) ? "uint64" : (spec.mType.IsSigned || spec.mType.Size < 8) ? "int64" : "uint64", value);
		case .Float:
			if (spec.mType == typeof(float))
				code.AppendF("{}_w.WriteFloat({});\n", indent, value);
			else
				code.AppendF("{}_w.WriteNumber((double){});\n", indent, value);
		case .String:
			code.AppendF("{}JsonBeef.JsonBind.WriteString(_w, {});\n", indent, value);
		case .Enum:
			let typeName = spec.mType.GetFullName(.. scope .());
			if (spec.mEnumNumbers)
			{
				code.AppendF("{}if (", indent);
				EnumEmit.EmitIsCase(code, spec.mType, value);
				code.AppendF(")\n{}\t_w.WriteNumber((int64){});\n{}else\n{}\tJsonBeef.JsonBind.InvalidEnum(_w, {}, (int64){});\n", indent, value, indent, indent, Literal.Append(.. scope .(), typeName), value);
			}
			else
			{
				code.AppendF("{}switch ({})\n{}{{\n", indent, value, indent);
				for (let field in spec.mType.GetFields())
				{
					if (field.IsEnumCase && !EnumEmit.RepeatsAValue(spec.mType, field))
						code.AppendF("{}case .{}: _w.WriteString({});\n", indent, field.Name, Literal.Append(.. scope .(), Naming.Apply(field.Name, CaseNaming(e), .. scope .())));
				}
				code.AppendF("{}default: JsonBeef.JsonBind.InvalidEnum(_w, {}, (int64){});\n{}}}\n", indent, Literal.Append(.. scope .(), typeName), value, indent);
			}
		case .Converter:
			code.AppendF("{}{}.Write({}, _w);\n", indent, spec.mConverter.GetFullName(.. scope .()), value);
		case .Nullable:
			let local = e.Local("nv", .. scope .());
			code.AppendF("{0}if ({1}.HasValue)\n{0}{{\n{0}\tlet {2} = {1}.Value;\n", indent, value, local);
			EmitWriteValue(e, inner, spec.mItem, local);
			code.AppendF("{0}}}\n{0}else\n{0}\t_w.WriteNull();\n", indent);
		case .Object:
			if (spec.mType.IsValueType)
				code.AppendF("{}{}.JsonWrite(_w);\n", indent, value);
			else
				code.AppendF("{0}if ({1} == null)\n{0}\t_w.WriteNull();\n{0}else\n{0}\t{1}.JsonWrite(_w);\n", indent, value);
		case .List:
			let item = e.Local("e", .. scope .());
			code.AppendF("{0}if ({1} == null)\n{0}\t_w.WriteNull();\n{0}else\n{0}{{\n{0}\t_w.WriteStartArray();\n{0}\tfor (let {2} in {1})\n{0}\t{{\n", indent, value, item);
			EmitWriteValue(e, scope $"{inner}\t", spec.mItem, item);
			code.AppendF("{0}\t}}\n{0}\t_w.WriteEndArray();\n{0}}}\n", indent);
		case .Dictionary:
			let entry = e.Local("kv", .. scope .());
			code.AppendF("{0}if ({1} == null)\n{0}\t_w.WriteNull();\n{0}else\n{0}{{\n{0}\t_w.WriteStartObject();\n{0}\tfor (let {2} in {1})\n{0}\t{{\n", indent, value, entry);
			let body = scope $"{inner}\t";
			let key = e.Local("key", .. scope .());
			EmitKeyText(e, body, spec, scope $"{entry}.key", key, true);
			code.AppendF("{}_w.WritePropertyName({});\n", body, key);
			EmitWriteValue(e, body, spec.mItem, scope $"{entry}.value");
			code.AppendF("{0}\t}}\n{0}\t_w.WriteEndObject();\n{0}}}\n", indent);
		default:
		}
	}

	/// Declares `local` as the member name for the dictionary key `key` (a null String key, or an enum
	/// value that is no case, skips the entry; with `writer`, the latter is a writer error).
	[Comptime]
	static void EmitKeyText(Emitter e, StringView indent, ValueSpec spec, StringView key, StringView local, bool writer)
	{
		let code = e.mCode;
		switch (spec.mKeyKind)
		{
		case .String:
			code.AppendF("{0}if ({1} == null)\n{0}\tcontinue;\n{0}StringView {2} = {1};\n", indent, key, local);
		case .Integer:
			code.AppendF("{}let {} = scope String();\n{}(({}){}).ToString({});\n", indent, local, indent, TypeShapes.IsUInt64(spec.mKeyType) ? "uint64" : "int64", key, local);
		default:
			let typeName = spec.mKeyType.GetFullName(.. scope .());
			code.AppendF("{}StringView {};\n{}switch ({})\n{}{{\n", indent, local, indent, key, indent);
			for (let field in spec.mKeyType.GetFields())
			{
				if (field.IsEnumCase && !EnumEmit.RepeatsAValue(spec.mKeyType, field))
					code.AppendF("{}case .{}: {} = {};\n", indent, field.Name, local, Literal.Append(.. scope .(), Naming.Apply(field.Name, CaseNaming(e), .. scope .())));
			}
			if (writer)
				code.AppendF("{0}default:\n{0}\tJsonBeef.JsonBind.InvalidEnum(_w, {1}, (int64){2});\n{0}\tcontinue;\n{0}}}\n", indent, Literal.Append(.. scope .(), typeName), key);
			else
				code.AppendF("{0}default:\n{0}\treturn .Err(JsonBeef.JsonBind.InvalidEnumError({1}, (int64){2}));\n{0}}}\n", indent, Literal.Append(.. scope .(), typeName), key);
		}
	}

	// Writing into a JsonNode, in place

	[Comptime]
	static void EmitWriteNode(Emitter e, TypePlan plan, JsonObjectAttribute attribute)
	{
		let code = e.mCode;
		code.Append("\tJsonBeef.JsonBind.MakeObject(_node);\n");
		if (!plan.mDiscriminator.IsEmpty)
			code.AppendF("\tJsonBeef.JsonBind.SetText(_node.Set({}), {});\n", Literal.Append(.. scope .(), plan.mDiscriminator), Literal.Append(.. scope .(), plan.mTypeName));
		for (let field in plan.mFields)
		{
			let value = scope $"this.{field.mField.Name}";
			let name = Literal.Append(.. scope .(), field.mName);
			e.mNaming = field.mNaming;
			for (let alias in field.mAliases)
				code.AppendF("\tJsonBeef.JsonBind.RenameAlias(_node, {}, {});\n", name, Literal.Append(.. scope .(), alias));
			if (attribute.OmitNulls && field.mSpec.CanBeNull)
			{
				code.AppendF("\tif (!({}))\n\t\t_node.RemoveMember({});\n\telse\n\t{{\n", NotNullExpr(field.mSpec, value, .. scope .()), name);
				code.AppendF("\t\tlet _c = _node.Set({});\n", name);
				EmitWriteNodeValue(e, "\t\t", field.mSpec, value, "_c");
				code.Append("\t}\n");
			}
			else
			{
				code.AppendF("\t{{\n\t\tlet _c = _node.Set({});\n", name);
				EmitWriteNodeValue(e, "\t\t", field.mSpec, value, "_c");
				code.Append("\t}\n");
			}
		}
		code.Append("\treturn .Ok;\n");
	}

	/// Writes `value` into the node `node`: unchanged values left as they are, containers updated in
	/// place (array elements by position, dictionary members by key).
	[Comptime]
	static void EmitWriteNodeValue(Emitter e, StringView indent, ValueSpec spec, StringView value, StringView node)
	{
		let code = e.mCode;
		let inner = scope $"{indent}\t";
		switch (spec.mKind)
		{
		case .Bool:
			code.AppendF("{}JsonBeef.JsonBind.SetBool({}, {});\n", indent, node, value);
		case .Integer:
			if (TypeShapes.IsUInt64(spec.mType) || (!spec.mType.IsSigned && spec.mType.Size == 8))
				code.AppendF("{}JsonBeef.JsonBind.SetUInt64({}, (uint64){});\n", indent, node, value);
			else
				code.AppendF("{}JsonBeef.JsonBind.SetInteger({}, (int64){});\n", indent, node, value);
		case .Float:
			if (spec.mType == typeof(float))
				code.AppendF("{}Try!(JsonBeef.JsonBind.SetFloat({}, {}));\n", indent, node, value);
			else
				code.AppendF("{}Try!(JsonBeef.JsonBind.SetDouble({}, (double){}));\n", indent, node, value);
		case .String:
			code.AppendF("{}Try!(JsonBeef.JsonBind.SetString({}, {}));\n", indent, node, value);
		case .Enum:
			let typeName = spec.mType.GetFullName(.. scope .());
			if (spec.mEnumNumbers)
			{
				code.AppendF("{}if (!(", indent);
				EnumEmit.EmitIsCase(code, spec.mType, value);
				code.AppendF("))\n{}\treturn .Err(JsonBeef.JsonBind.InvalidEnumError({}, (int64){}));\n{}JsonBeef.JsonBind.SetInteger({}, (int64){});\n", indent, Literal.Append(.. scope .(), typeName), value, indent, node, value);
			}
			else
			{
				code.AppendF("{}switch ({})\n{}{{\n", indent, value, indent);
				for (let field in spec.mType.GetFields())
				{
					if (field.IsEnumCase && !EnumEmit.RepeatsAValue(spec.mType, field))
						code.AppendF("{}case .{}: JsonBeef.JsonBind.SetText({}, {});\n", indent, field.Name, node, Literal.Append(.. scope .(), Naming.Apply(field.Name, CaseNaming(e), .. scope .())));
				}
				code.AppendF("{}default: return .Err(JsonBeef.JsonBind.InvalidEnumError({}, (int64){}));\n{}}}\n", indent, Literal.Append(.. scope .(), typeName), value, indent);
			}
		case .Converter:
			let text = e.Local("ct", .. scope .());
			let writer = e.Local("cw", .. scope .());
			code.AppendF("{0}{{\n{1}let {2} = scope String();\n{1}let {3} = scope JsonBeef.JsonWriter({2});\n{1}{4}.Write({5}, {3});\n{1}Try!({3}.Finish());\n{1}Try!(JsonBeef.JsonBind.SetJson({6}, {2}));\n{0}}}\n",
				indent, inner, text, writer, spec.mConverter.GetFullName(.. scope .()), value, node);
		case .Nullable:
			let local = e.Local("nv", .. scope .());
			code.AppendF("{0}if ({1}.HasValue)\n{0}{{\n{0}\tlet {2} = {1}.Value;\n", indent, value, local);
			EmitWriteNodeValue(e, inner, spec.mItem, local, node);
			code.AppendF("{0}}}\n{0}else\n{0}\tJsonBeef.JsonBind.SetNull({1});\n", indent, node);
		case .Object:
			if (spec.mType.IsValueType)
				code.AppendF("{}Try!({}.JsonWrite({}));\n", indent, value, node);
			else
				code.AppendF("{0}if ({1} == null)\n{0}\tJsonBeef.JsonBind.SetNull({2});\n{0}else\n{0}\tTry!({1}.JsonWrite({2}));\n", indent, value, node);
		case .List:
			let cursor = e.Local("ac", .. scope .());
			let item = e.Local("e", .. scope .());
			let child = e.Local("n", .. scope .());
			code.AppendF("{0}if ({1} == null)\n{0}\tJsonBeef.JsonBind.SetNull({2});\n{0}else\n{0}{{\n{0}\tvar {3} = JsonBeef.JsonArrayCursor({2});\n{0}\tfor (let {4} in {1})\n{0}\t{{\n{0}\t\tlet {5} = {3}.Next();\n",
				indent, value, node, cursor, item, child);
			EmitWriteNodeValue(e, scope $"{inner}\t", spec.mItem, item, child);
			code.AppendF("{0}\t}}\n{0}\t{1}.Trim();\n{0}}}\n", indent, cursor);
		case .Dictionary:
			let members = e.Local("mw", .. scope .());
			let entry = e.Local("kv", .. scope .());
			let child = e.Local("n", .. scope .());
			let key = e.Local("key", .. scope .());
			code.AppendF("{0}if ({1} == null)\n{0}\tJsonBeef.JsonBind.SetNull({2});\n{0}else\n{0}{{\n{0}\tlet {3} = scope JsonBeef.JsonMemberWriter({2});\n{0}\tfor (let {4} in {1})\n{0}\t{{\n",
				indent, value, node, members, entry);
			let body = scope $"{inner}\t";
			EmitKeyText(e, body, spec, scope $"{entry}.key", key, false);
			code.AppendF("{}let {} = Try!({}.Member({}));\n", body, child, members, key);
			EmitWriteNodeValue(e, body, spec.mItem, scope $"{entry}.value", child);
			code.AppendF("{0}\t}}\n{0}\t{1}.Finish();\n{0}}}\n", indent, members);
		default:
		}
	}

}
