def peak_mib
  raise "unsupported rusage" unless Fiddle::SIZEOF_LONG == 8
  data = "\0".b * 256
  fn = Fiddle::Function.new(Fiddle::Handle::DEFAULT["getrusage"],
                            [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT)
  raise "getrusage" unless fn.call(0, data).zero?
  (data.byteslice(32, 8).unpack1("l!") / (RUBY_PLATFORM.include?("darwin") ? 1048576.0 : 1024.0)).round(1)
end

module ValidationMemory
  def self.rss
    # macOS getrusage is a high-water mark. Collect current residency separately.
    return unless RUBY_PLATFORM.include?("darwin")
    lib = Fiddle::Handle::DEFAULT
    task = Fiddle::Pointer.new(lib["mach_task_self_"])[0, 4].unpack1("L")
    int = Fiddle::TYPE_INT
    ptr = Fiddle::TYPE_VOIDP
    fn = Fiddle::Function.new(lib["task_info"], [int, int, ptr, ptr], int)
    info = "\0".b * 256
    count = [64].pack("L")
    return unless fn.call(task, 20, info, count).zero?
    (info.unpack1("@8Q") / 1048576.0).round(1)
  rescue Fiddle::DLError
    nil
  end
end
