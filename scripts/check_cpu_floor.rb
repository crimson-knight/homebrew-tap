# Proves a binary runs on the oldest CPU its bottle serves: every instruction above that
# floor must sit in code that picks it at run time. Floors:
#
#   x86-64    the x86-64 baseline as qemu64 models it: SSE, SSE2, SSE3 and CMPXCHG16B.
#             Above it: SSSE3, SSE4.1, SSE4.2, POPCNT, LZCNT, BMI1, BMI2, ADX, MOVBE,
#             AES-NI, PCLMULQDQ, SHA, RDRAND/RDSEED, XSAVE, and every VEX or EVEX
#             instruction (AVX, AVX2, FMA, F16C, AVX-512, vzeroupper) on any register.
#             TZCNT is allowed: it is `rep bsf`, which every x86-64 CPU runs as BSF.
#   armv8.0   `generic` AArch64: Armv8.0-A with NEON. Above it: LSE atomics, RCPC,
#             dotprod, I8MM, BF16, SVE/SME, CRC32, AES/SHA/PMULL/SHA3, FP16 arithmetic
#             and the Armv8.5 flag and rounding instructions.
#   apple-m1  the M1 core. Above it: I8MM, BF16 and SVE/SME (M2 and later).
#
# Code allowed above the floor (each instruction is counted and shown):
#   - the functions list_dispatched_functions.rb read from the source the binary was
#     built from (--dispatched FILE): @[TargetFeature] kernels and functions running
#     Beryl's inline assembly, each behind a ProcessorFeatures check; and
#   - on x86-64, Beryl's constant-time AVX2 table select
#     (FieldsInAssembly.select_entry_avx2_statement), which is @[AlwaysInline] and so
#     lands inside callers such as TLS::ClientHandshake#complete. It is allowed only in
#     its exact shape (`vmovq REG,%xmm13`, `vpbroadcastq %xmm13,%ymm13`, the macro's own
#     AVX2 instructions, `vzeroupper`) and only where the straight-line code that
#     reaches it is entered solely through a branch on a ProcessorFeatures::HAS_AVX2
#     flag being set (the byte its const_init stores), so a call site without the
#     check fails.
#
# usage: ruby scripts/check_cpu_floor.rb --floor FLOOR --objdump OBJDUMP [--dispatched FILE]... BINARY...
require "open3"

X86_SETS = {
  "SSSE3" => %w[pshufb phaddw phaddd phaddsw phsubw phsubd phsubsw pmaddubsw pmulhrsw psignb psignw psignd pabsb pabsw pabsd palignr],
  "SSE4.1" => %w[pblendvb blendps blendpd blendvps blendvpd pblendw dpps dppd extractps insertps pminsb pminsd pminuw pminud pmaxsb pmaxsd pmaxuw pmaxud pmovsxbw pmovsxbd pmovsxbq pmovsxwd pmovsxwq pmovsxdq pmovzxbw pmovzxbd pmovzxbq pmovzxwd pmovzxwq pmovzxdq pmuldq pmulld ptest roundps roundpd roundss roundsd pcmpeqq packusdw pextrb pextrd pextrq pinsrb pinsrd pinsrq phminposuw mpsadbw movntdqa],
  "SSE4.2" => %w[pcmpgtq pcmpestri pcmpestrm pcmpistri pcmpistrm crc32b crc32w crc32l crc32q crc32],
  "POPCNT" => %w[popcnt popcntw popcntl popcntq],
  "LZCNT" => %w[lzcnt lzcntw lzcntl lzcntq],
  "BMI1" => %w[andn andnl andnq bextr bextrl bextrq blsi blsil blsiq blsmsk blsmskl blsmskq blsr blsrl blsrq],
  "BMI2" => %w[bzhi bzhil bzhiq mulx mulxl mulxq pdep pdepl pdepq pext pextl pextq rorx rorxl rorxq sarx sarxl sarxq shlx shlxl shlxq shrx shrxl shrxq],
  "MOVBE" => %w[movbe movbew movbel movbeq],
  "ADX" => %w[adcx adcxl adcxq adox adoxl adoxq],
  "AES/PCLMUL" => %w[aesenc aesenclast aesdec aesdeclast aesimc aeskeygenassist pclmulqdq pclmullqlqdq pclmulhqlqdq pclmullqhqdq pclmulhqhqdq],
  "SHA" => %w[sha1rnds4 sha1nexte sha1msg1 sha1msg2 sha256rnds2 sha256msg1 sha256msg2],
  "RDRAND/RDSEED" => %w[rdrand rdrandl rdrandq rdseed rdseedl rdseedq],
  "XSAVE" => %w[xgetbv xsave xsaveopt xsavec xrstor],
}.each_with_object({}) { |(set, list), by_mnemonic| list.each { |mnemonic| by_mnemonic[mnemonic] = set } }

ARM_RULES = [
  ["LSE atomics (v8.1)", /\A(ldadd|ldclr|ldeor|ldset|ldsmax|ldsmin|ldumax|ldumin|stadd|stclr|steor|stset|swp|casp?)(a|l|al)?(b|h)?\z/],
  ["RCPC (v8.3)", /\Aldapr/],
  ["dotprod (v8.2)", /\A(sdot|udot)\z/],
  ["I8MM (v8.6)", /\A(smmla|ummla|usmmla|usdot|sudot)\z/],
  ["BF16 (v8.6)", /\A(bfcvt|bfcvtn2?|bfdot|bfmmla|bfmlal[bt])\z/],
  ["SVE/SME", /\A(smstart|smstop|ptrue|whilelo|ld1[bhwd]|st1[bhwd])\z/],
  ["CRC32", /\Acrc32/],
  ["AES/SHA/PMULL/SHA3", /\A(aese|aesd|aesmc|aesimc|sha1[a-z0-9]*|sha256[a-z0-9]*|sha512[a-z0-9]*|pmull2?|eor3|rax1|xar|bcax)\z/],
  ["v8.5 (flagm/frint)", /\A(frint32[xz]|frint64[xz]|axflag|xaflag|cfinv)\z/],
].freeze
ABOVE_APPLE_M1 = ["I8MM (v8.6)", "BF16 (v8.6)", "SVE/SME"].freeze

TABLE_SELECT_INSTRUCTION = /\A(?:vmovq|vpbroadcastq|vpcmpeqq|vpxor|vpand|vpor|vpsubq|vmovdqu|vzeroupper)\z/
FUNCTION_HEADER = /\A[0-9a-f]+ <(.*)>:\s*\z/
INSTRUCTION_LINE = /\A\s*([0-9a-f]+):\s+(?:(?:lock|rep|repe|repz|repne|repnz|notrack|data16|bnd)\s+)*([a-z][a-z0-9.]*)\b\s*(.*)\z/
ADDRESS_NOTE = /#\s*(?:0x)?([0-9a-f]+)/
BRANCH_TARGET = /\A(?:0x)?([0-9a-f]+)\s+</

Instruction = Struct.new(:address, :mnemonic, :operands)

floor = nil
objdump = "objdump"
list_of_dispatched_files = []
list_of_arguments = ARGV.dup
list_of_binaries = []
until list_of_arguments.empty?
  argument = list_of_arguments.shift
  case argument
  when "--floor" then floor = list_of_arguments.shift
  when "--objdump" then objdump = list_of_arguments.shift
  when "--dispatched" then list_of_dispatched_files << list_of_arguments.shift
  else list_of_binaries << argument
  end
end
abort "usage: check_cpu_floor.rb --floor x86-64|armv8.0|apple-m1 [--objdump OBJDUMP] [--dispatched FILE]... BINARY..." unless %w[x86-64 armv8.0 apple-m1].include?(floor) && !list_of_binaries.empty?

# "TYPE SEP NAME" lines from list_dispatched_functions.rb, as symbol patterns. A Crystal
# symbol is *TYPE::name<args>:return for a class method and *TYPE#name<args>:return for
# an instance method; a method inherited from a module reads *TYPE~at~MODULE#name.
# Mach-O symbols carry a leading underscore and write ~at~ as @.
def dispatched_pattern(line)
  type_name, _separator, method_name = line.split(" ", 3)
  name_pattern = method_name.split("*", -1).map { |part| Regexp.escape(part) }.join("[A-Za-z0-9_]*")
  return /\A_?\*#{name_pattern}(?:<|:|\.|\z)/ if type_name == "<top>"

  type_pattern = type_name.split("::").map { |segment| segment == "*" ? "(?:[A-Za-z0-9_]+(?:\\([^)]*\\))?::?)*" : Regexp.escape(segment) + "(?:\\([^)]*\\))?" }.join("::")
  type_pattern = type_pattern.gsub("::(?:[A-Za-z0-9_]+(?:\\([^)]*\\))?::?)*", "(?:::[A-Za-z0-9_]+(?:\\([^)]*\\))?)*")
  /\A_?\*(?:[^<]*(?:~at~|@))?#{type_pattern}(?:::|#)#{name_pattern}(?:<|:|\.|\z)/
end

# A constant's initializer (~TYPE::NAME:const_init) of a type named exactly in the list
# runs that type's dispatched code once (ProcessorFeatures reads XCR0 with xgetbv only
# after CPUID reports OSXSAVE), so it counts as dispatched too.
def const_init_pattern(line)
  type_name = line.split(" ", 3).first
  return nil if type_name.include?("*") || type_name == "<top>"

  /\A_?~#{Regexp.escape(type_name)}::[A-Z][A-Z0-9_]*:const_init\z/
end

list_of_dispatched_lines = list_of_dispatched_files.flat_map do |path|
  File.readlines(path).map(&:chomp).reject { |line| line.strip.empty? || line.start_with?("#") }
end
list_of_dispatched_patterns = list_of_dispatched_lines.map { |line| dispatched_pattern(line) } +
                              list_of_dispatched_lines.map { |line| const_init_pattern(line) }.compact.uniq

def x86_set_of(instruction)
  mnemonic, operands = instruction.mnemonic, instruction.operands
  return nil if mnemonic.start_with?("tzcnt")

  set = X86_SETS[mnemonic]
  return set if set
  return nil unless mnemonic.start_with?("v") && !%w[verr verw].include?(mnemonic)
  return "AVX-512" if operands.match?(/%zmm|%k[0-7]\b|\{/)
  return "FMA" if mnemonic.match?(/\Avfn?m(add|sub)/)
  return "F16C" if mnemonic.match?(/\Avcvt(ph2ps|ps2ph)\z/)
  return "AVX/AVX2 (ymm)" if operands.include?("%ymm")

  "AVX (VEX)"
end

def arm_set_of(instruction, floor)
  mnemonic, operands = instruction.mnemonic, instruction.operands
  set = ARM_RULES.find { |_, rule| mnemonic.match?(rule) }&.first
  set ||= "SVE/SME" if operands.match?(/\bz\d+\.|\bp\d+\/[zm]\b|\bza\b/)
  set ||= "FP16 arithmetic (v8.2)" if mnemonic.match?(/\Af(add|sub|mul|div|madd|msub|nmul|sqrt|abs|neg|cmp|max|min)/) && operands.match?(/\bh\d+\b|\.[48]h\b/)
  return nil unless set
  return nil if floor == "apple-m1" && !ABOVE_APPLE_M1.include?(set)

  set
end

def read_functions(objdump, path)
  disassembly, status = Open3.capture2(objdump, "-d", "--no-show-raw-insn", path)
  abort "objdump failed on #{path}" unless status.success?
  list_of_functions = []
  disassembly.each_line do |line|
    line = line.chomp
    if (match = line.match(FUNCTION_HEADER))
      list_of_functions << [match[1], []]
    elsif (match = line.match(INSTRUCTION_LINE)) && !list_of_functions.empty?
      list_of_functions.last[1] << Instruction.new(match[1].to_i(16), match[2], match[3].strip)
    end
  end
  list_of_functions
end

# The addresses const_init stores each ProcessorFeatures::HAS_AVX2 flag at.
def has_avx2_addresses(list_of_functions)
  list_of_functions.select { |name, _| name.match?(/ProcessorFeatures::HAS_AVX2:const_init\z/) }.flat_map do |_, list_of_instructions|
    list_of_instructions.select { |instruction| instruction.mnemonic.start_with?("mov") && instruction.operands.match?(/,\s*-?(?:0x)?[0-9a-f]*\(%rip\)/) }
                        .map { |instruction| instruction.operands[ADDRESS_NOTE, 1]&.to_i(16) }.compact
  end
end

UNCONDITIONAL = /\A(?:jmp|jmpq|ret|retq|ud2|hlt)\z/
CONDITIONAL = /\Aj(?!mp)[a-z]+\z/

# Whether the flags a conditional branch at *index* tests come from reading a HAS_AVX2
# byte: `cmpb $0x0,FLAG(%rip)`, or a load of FLAG followed by `test`, just before it.
def branch_tests_flag?(list_of_instructions, index, set_of_flag_addresses)
  window = list_of_instructions[[index - 3, 0].max...index]
  flag_read = window.rindex { |instruction| set_of_flag_addresses.include?(instruction.operands[ADDRESS_NOTE, 1]&.to_i(16)) }
  return false unless flag_read

  reader = window[flag_read]
  between = window[(flag_read + 1)..-1]
  if reader.mnemonic.match?(/\Acmpb?\z/) && reader.operands.start_with?("$0x0,")
    between.none? { |instruction| instruction.mnemonic.match?(/\A(?:cmp|test|add|sub|and|or|xor|inc|dec)/) }
  elsif reader.mnemonic.match?(/\Amov/)
    between.size == 1 && between.first.mnemonic.match?(/\Atest/)
  else
    false
  end
end

# Whether the straight-line code that runs into instruction *index* is entered only when
# a HAS_AVX2 flag is set.
def guarded_by_has_avx2?(list_of_instructions, index, set_of_flag_addresses, jump_sources_by_target)
  start = index
  while start > 0
    previous = list_of_instructions[start - 1]
    break if previous.mnemonic.match?(UNCONDITIONAL) || previous.mnemonic.match?(CONDITIONAL)
    break if jump_sources_by_target.key?(list_of_instructions[start].address)

    start -= 1
  end
  entry = list_of_instructions[start]
  list_of_sources = jump_sources_by_target.fetch(entry.address, [])
  previous_index = start - 1
  previous = previous_index >= 0 ? list_of_instructions[previous_index] : nil
  if previous && previous.mnemonic.match?(CONDITIONAL)
    # Fall-through entry: `je/jz PORTABLE` after the flag read, and no other way in.
    %w[je jz].include?(previous.mnemonic) && list_of_sources.empty? &&
      branch_tests_flag?(list_of_instructions, previous_index, set_of_flag_addresses)
  elsif previous.nil? || previous.mnemonic.match?(UNCONDITIONAL)
    # Branch entry: every way in is `jne/jnz ENTRY` after the flag read.
    !list_of_sources.empty? && list_of_sources.all? do |source_index|
      %w[jne jnz].include?(list_of_instructions[source_index].mnemonic) &&
        branch_tests_flag?(list_of_instructions, source_index, set_of_flag_addresses)
    end
  else
    false
  end
end

is_passing = true
list_of_binaries.each do |path|
  list_of_functions = read_functions(objdump, path)
  set_of_flag_addresses = floor == "x86-64" ? has_avx2_addresses(list_of_functions) : []
  count_by_set = Hash.new(0)
  count_by_function = Hash.new(0)
  dispatched_count = 0
  table_select_count = 0
  unguarded_table_selects = []
  list_of_functions.each do |name, list_of_instructions|
    is_dispatched = list_of_dispatched_patterns.any? { |pattern| name.match?(pattern) }
    jump_sources_by_target = nil
    inside_table_select = false
    list_of_instructions.each_with_index do |instruction, index|
      set = floor == "x86-64" ? x86_set_of(instruction) : arm_set_of(instruction, floor)
      if floor == "x86-64" && !is_dispatched
        following = list_of_instructions[index + 1]
        if instruction.mnemonic == "vmovq" && instruction.operands.end_with?("%xmm13") &&
           following && following.mnemonic == "vpbroadcastq" && following.operands.match?(/\A%xmm13,\s*%ymm13\z/)
          inside_table_select = true
          jump_sources_by_target ||= list_of_instructions.each_with_index.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |(candidate, candidate_index), sources|
            next unless candidate.mnemonic.match?(CONDITIONAL) || candidate.mnemonic.match?(/\Ajmpq?\z/)

            target = candidate.operands[BRANCH_TARGET, 1]
            sources[target.to_i(16)] << candidate_index if target
          end
          table_select_count += 1
          unless guarded_by_has_avx2?(list_of_instructions, index, set_of_flag_addresses, jump_sources_by_target)
            unguarded_table_selects << "#{name[0, 140]} at 0x#{instruction.address.to_s(16)}"
          end
        end
        if inside_table_select
          inside_table_select = false if instruction.mnemonic == "vzeroupper"
          next if instruction.mnemonic.match?(TABLE_SELECT_INSTRUCTION) && !instruction.operands.match?(/%zmm|%k[0-7]\b|\{/)
        end
      end
      next unless set

      if is_dispatched
        dispatched_count += 1
      else
        count_by_set[set] += 1
        count_by_function[name] += 1
      end
    end
  end

  summary = "static  #{path} (floor #{floor}): #{dispatched_count} instructions above the floor in dispatched functions"
  summary += ", #{table_select_count} AVX2 table selects (#{table_select_count - unguarded_table_selects.size} behind HAS_AVX2)" if floor == "x86-64"
  if count_by_set.empty? && unguarded_table_selects.empty?
    puts "#{summary}; none anywhere else"
  else
    is_passing = false
    puts "#{summary}; outside them: #{count_by_set.sort.map { |set, count| "#{set}=#{count}" }.join(", ")} in #{count_by_function.size} functions, for example:"
    count_by_function.sort_by { |_, count| -count }.first(8).each { |name, count| puts "          #{count} #{name[0, 140]}" }
    unguarded_table_selects.first(8).each { |where| puts "          AVX2 table select not behind HAS_AVX2: #{where}" }
  end
end
exit(is_passing ? 0 : 1)
