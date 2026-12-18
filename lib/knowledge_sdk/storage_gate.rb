# frozen_string_literal: true

module KnowledgeSDK
  # The Vault directory is the cross-process lock identity, including aliases.
  # The runtime sentinel carries no path, key, policy or recovery instructions.
  module StorageGate
    class Unavailable < KnowledgeSDK::Error
      def initialize
        super("storage_recovery_required")
      end
    end

    module_function

    def marker(root)
      root.join(KnowledgeSDK::RUNTIME_PATH, "storage.pending")
    end

    def read(root, &block)
      synchronize(root, false, &block)
    end

    def write(root, &block)
      synchronize(root, true, &block)
    end

    def synchronize(root, exclusive)
      path = Pathname.new(root).expand_path
      return yield unless path.directory? || exclusive
      stat = path.stat
      key = [Process.pid, stat.dev, stat.ino]
      held = Thread.current[:kg_storage_gate] ||= {}
      if held[key]
        raise Unavailable if exclusive
        return yield
      end
      File.open(path) do |directory|
        mode = exclusive ? File::LOCK_EX : File::LOCK_SH
        raise Unavailable unless directory.flock(exclusive ? mode : mode | File::LOCK_NB)
        pending = marker(path)
        raise Unavailable if !exclusive && (pending.exist? || pending.symlink?)
        held[key] = true
        begin
          yield
        ensure
          held.delete(key)
        end
      end
    end

    # Wrap public methods without changing positional/keyword argument semantics.
    def guard(klass, names, variable = :@vault_root)
      wrapper = Module.new
      names.each do |name|
        wrapper.define_method(name) do |*args, &block|
          StorageGate.read(instance_variable_get(variable)) { super(*args, &block) }
        end
        wrapper.send(:ruby2_keywords, name) if wrapper.respond_to?(:ruby2_keywords, true)
      end
      klass.prepend(wrapper)
    end
  end
end
