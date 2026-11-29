# Lists the functions whose code may run above the CPU floor because they pick it at
# run time, read from Crystal source at the commits a bottle was built from:
#
#   - every def marked @[TargetFeature(...)] (Crystal::BigNum's BMI2/ADX kernels), and
#   - every def whose body runs inline assembly: an `asm(` of its own, or a macro that
#     expands to one (Beryl's cryptography writes its processor paths as such macros,
#     each behind a ProcessorFeatures check).
#
# Each output line is "TYPE SEPARATOR NAME", for example
#   Crystal::Beryl::Crypto::V1::GaloisCounterModeWithProcessorInstructions :: encrypt_counter_groups
# where SEPARATOR is "::" for a class method and "#" for an instance method, and TYPE
# is <top> for a method defined outside any type.
# check_cpu_floor.rb matches binary symbols against these lines.
#
# usage: ruby scripts/list_dispatched_functions.rb SOURCE_DIRECTORY...
OPENER = /\A(\s*)(?:(?:private|protected|abstract)\s+)*(module|class|struct|enum|lib|def|macro)\s+((?:\{\{.*?\}\}|[^\s(])+)/
# An annotation line, possibly inside a macro condition: {% if v %}@[TargetFeature("+bmi2")]{% end %}
ANNOTATION_LINE = /\A\s*(?:\{%[^%]*%\}\s*)?@\[([A-Za-z:]+)/

Block = Struct.new(:kind, :name, :indent, :list_of_lines, :list_of_annotations)

def read_list_of_blocks(path)
  list_of_blocks = []
  list_of_open_blocks = []
  list_of_annotations = []
  File.foreach(path) do |line|
    line = line.chomp
    list_of_open_blocks.each { |block| block.list_of_lines << line }
    if line.match?(ANNOTATION_LINE)
      list_of_annotations.concat(line.scan(/@\[([A-Za-z:]+)/).flatten)
      next
    end
    if (match = line.match(OPENER))
      indent, kind, name = match[1].size, match[2], match[3]
      is_one_line = kind == "def" && (line.match?(/\bend\s*\z/) || line.match?(/\)\s*(?::\s*\S+\s*)?=\s/))
      block = Block.new(kind, name.sub(/[(<].*\z/, ""), indent, [line], list_of_annotations)
      list_of_annotations = []
      if is_one_line
        list_of_blocks << [list_of_open_blocks.dup, block]
      else
        list_of_open_blocks << block
      end
      next
    end
    list_of_annotations = [] unless line.strip.empty? || line.strip.start_with?("#")
    if (match = line.match(/\A(\s*)end\b/)) && (open_block = list_of_open_blocks.last) && open_block.indent == match[1].size
      list_of_open_blocks.pop
      list_of_blocks << [list_of_open_blocks.dup, open_block]
    end
  end
  list_of_blocks
end

list_of_directories = ARGV
abort "usage: list_dispatched_functions.rb SOURCE_DIRECTORY..." if list_of_directories.empty?
list_of_files = list_of_directories.flat_map do |directory|
  abort "no directory #{directory}" unless File.directory?(directory)
  Dir.glob(File.join(directory, "**", "*.cr")).sort
end

list_of_entries = list_of_files.flat_map { |path| read_list_of_blocks(path) }

# An `asm(` with an empty template ("") is a value barrier for constant-time code: it
# emits no instruction, so it does not make a function dispatched.
INSTRUCTION_ASSEMBLY = /\basm\((?!\s*""\s*[:)])/

def code_of(line)
  line.sub(/\A\s*#.*\z/, "")
end

def calls_macro?(code, name)
  code.match?(/(?:\A|[\s.(])#{Regexp.escape(name)}\(/)
end

# Macros that expand to inline assembly, directly or through another such macro.
list_of_macros = list_of_entries.select { |_, block| block.kind == "macro" }
assembly_macro_names = {}
list_of_macros.each do |_, block|
  assembly_macro_names[block.name] = true if block.list_of_lines.drop(1).any? { |line| code_of(line).match?(INSTRUCTION_ASSEMBLY) }
end
loop do
  list_of_added = list_of_macros.reject { |_, block| assembly_macro_names[block.name] }.select do |_, block|
    block.list_of_lines.drop(1).any? { |line| assembly_macro_names.keys.any? { |name| calls_macro?(code_of(line), name) } }
  end
  break if list_of_added.empty?

  list_of_added.each { |_, block| assembly_macro_names[block.name] = true }
end

def runs_assembly?(block, assembly_macro_names)
  block.list_of_lines.drop(1).any? do |line|
    code = code_of(line)
    code.match?(INSTRUCTION_ASSEMBLY) || assembly_macro_names.keys.any? { |name| calls_macro?(code, name) }
  end
end

# A def written inside a macro lands in whatever type expands the macro, so its type is
# the types around the macro followed by "::*" (any type nested there). A name built by
# macro interpolation keeps its fixed text, with "*" for each {{ ... }} (mul_*_by_*).
list_of_lines = list_of_entries.map do |list_of_enclosing_blocks, block|
  next unless block.kind == "def"
  next unless block.list_of_annotations.include?("TargetFeature") || runs_assembly?(block, assembly_macro_names)

  is_inside_macro = list_of_enclosing_blocks.any? { |enclosing| enclosing.kind == "macro" }
  list_of_types = list_of_enclosing_blocks.take_while { |enclosing| enclosing.kind != "macro" }
                                         .select { |enclosing| %w[module class struct enum].include?(enclosing.kind) }
  type_name = list_of_types.map(&:name).join("::").split("::").reject(&:empty?).join("::")
  type_name += "::*" if is_inside_macro
  type_name = "<top>" if type_name.empty?
  method_name = block.name.delete_prefix("self.")
  method_name = method_name.gsub(/\{\{.*?\}\}/, "*").squeeze("*")
  separator = block.name.start_with?("self.") ? "::" : "#"
  "#{type_name} #{separator} #{method_name}"
end
puts list_of_lines.compact.uniq.sort
