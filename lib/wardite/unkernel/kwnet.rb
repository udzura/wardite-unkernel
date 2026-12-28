# frozen_string_literal: true

module Wardite
  module Unkernel
    # kwnet advertises checksum offload and TCP segmentation. libslirp
    # expects ordinary Ethernet frames with final IPv4 and TCP/UDP headers.
    module Kwnet
      module_function

      def port?(value)
        value.is_a?(Integer) && value.between?(1, 65_535)
      end

      def arguments(net, backend, forwards, guest_forwards)
        raise ArgumentError, "unknown network mode" unless [false, true, :loopback].include?(net)
        raise ArgumentError, "unknown network backend" unless [:slirp, :restricted, :drop].include?(backend)
        if backend != :slirp && net != true
          raise ArgumentError, "restricted and drop backends require net: true"
        end
        unless forwards.is_a?(Hash) && forwards.all? { |host, guest| port?(host) && port?(guest) }
          raise ArgumentError, "expected TCP port mappings from host to guest"
        end
        if (!net || backend == :drop) && !forwards.empty?
          raise ArgumentError, "TCP forwarding requires a slirp backend"
        end
        unless guest_forwards.is_a?(Hash) && (guest_forwards.empty? || backend == :restricted)
          raise ArgumentError, "guest_forwards requires the restricted backend"
        end
        return nil if !net || backend == :drop

        args = net == :loopback ? ["--loopback"] : []
        args << "--restricted" if backend == :restricted
        forwards.each { |host, guest| args.push("--forward", host.to_s, guest.to_s) }
        append_guest_forwards(args, guest_forwards)
      end

      def append_guest_forwards(args, guest_forwards)
        guest_forwards.each do |endpoint, path|
          unless endpoint.is_a?(Array) && endpoint.size == 2 && endpoint[0].is_a?(String) && port?(endpoint[1])
            raise ArgumentError, "expected a virtual IPv4 address and TCP port"
          end
          unless path.is_a?(String) && path.start_with?("/") && !path.include?("\0")
            raise ArgumentError, "expected an absolute Unix socket path"
          end
          args.push("--guestfwd", endpoint[0].dup, endpoint[1].to_s, path.dup)
        end
        args
      end

      def checksum(bytes)
        sum = bytes.unpack("n*").sum
        sum += bytes.getbyte(-1) << 8 if bytes.bytesize.odd?
        sum = (sum & 0xffff) + (sum >> 16) while sum > 0xffff
        ~sum & 0xffff
      end

      def transmit(frame)
        return if frame.bytesize < 14
        type = frame.unpack1("@12n")
        return yield(frame) if type == 0x0806 && frame.bytesize <= 1518 # ARP
        return unless type == 0x0800 && frame.bytesize >= 34 && frame.getbyte(14) >> 4 == 4

        ip_length = frame.unpack1("@16n")
        ihl = (frame.getbyte(14) & 15) * 4
        return unless ihl >= 20 && ip_length >= ihl && frame.bytesize >= 14 + ip_length
        protocol = frame.getbyte(23)
        if (frame.unpack1("@20n") & 0x3fff) != 0 || ![6, 17].include?(protocol)
          return yield(frame) if frame.bytesize <= 1518
          return
        end
        start = 14 + ihl
        end_pos = 14 + ip_length
        tcp = protocol == 6
        return if end_pos < start + (tcp ? 20 : 8)
        header = tcp ? (frame.getbyte(start + 12) >> 4) * 4 : 8
        return if (tcp && header < 20) || start + header > end_pos
        return if !tcp && ip_length > 1500

        offset = start + header
        seq = frame.byteslice(start + 4, 4).unpack1("N")
        id = frame.unpack1("@18n")
        loop do
          length = [1500 - ihl - header, end_pos - offset].min
          part = frame.byteslice(0, start + header) + frame.byteslice(offset, length)
          part[16, 4] = [ihl + header + length, id].pack("n2")
          part[24, 2] = "\0\0"
          part[24, 2] = [checksum(part.byteslice(14, ihl))].pack("n")
          if tcp
            part[start + 4, 4] = [seq].pack("N")
            flags = part.getbyte(start + 13)
            flags &= ~0x09 if offset + length < end_pos # FIN and PSH only on the final segment
            flags &= ~0x80 if offset > start + header # CWR only on the first
            part.setbyte(start + 13, flags)
          end
          field = start + (tcp ? 16 : 6)
          part[field, 2] = "\0\0"
          pseudo = part.byteslice(26, 8) + [protocol, header + length].pack("n2")
          sum = checksum(pseudo + part.byteslice(start..))
          part[field, 2] = [!tcp && sum.zero? ? 0xffff : sum].pack("n")
          yield part
          offset += length
          break if offset == end_pos
          seq += length
          id += 1
        end
      end
    end
  end
end
