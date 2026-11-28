require 'helper'
require 'tempfile'

module SSHKit
  module Backend
    class TestNetssh < UnitTest

      def teardown
        super
        # Reset config to defaults after each test
        backend.instance_variable_set :@config, nil
      end

      def backend
        @backend ||= Netssh
      end

      def test_net_ssh_configuration_options
        backend.configure do |ssh|
          ssh.pty = true
          ssh.connection_timeout = 30
          ssh.transfer_method = :sftp
          ssh.ssh_options = {
            keys: %w(/home/user/.ssh/id_rsa),
            forward_agent: false,
            auth_methods: %w(publickey password)
          }
        end

        assert_equal 30, backend.config.connection_timeout
        assert_equal :sftp, backend.config.transfer_method
        assert_equal true, backend.config.pty

        assert_equal %w(/home/user/.ssh/id_rsa),  backend.config.ssh_options[:keys]
        assert_equal false,                       backend.config.ssh_options[:forward_agent]
        assert_equal %w(publickey password),      backend.config.ssh_options[:auth_methods]
        assert_instance_of backend::KnownHosts,   backend.config.ssh_options[:known_hosts]
      end

      def test_transfer_method_prohibits_invalid_values
        error = assert_raises ArgumentError do
          backend.configure do |ssh|
            ssh.transfer_method = :nope
          end
        end

        assert_match ":nope is not a valid transfer method", error.message
      end

      def test_transfer_method_does_not_allow_nil
        error = assert_raises ArgumentError do
          backend.configure do |ssh|
            ssh.transfer_method = nil
          end
        end

        assert_match "nil is not a valid transfer method", error.message
      end

      def test_transfer_method_defaults_to_scp
        assert_equal :scp, backend.config.transfer_method
      end

      def test_host_can_override_transfer_method
        backend.configure do |ssh|
          ssh.transfer_method = :scp
        end

        host = Host.new("fake")
        host.transfer_method = :sftp

        netssh = backend.new(host)
        netssh.stubs(:with_ssh).yields(nil)

        netssh.send(:with_transfer, nil) do |transfer|
          assert_instance_of Netssh::SftpTransfer, transfer
        end
      end

      def test_netssh_ext
        assert_includes  Net::SSH::Config.default_files, "#{Dir.pwd}/.ssh/config"
      end

      def test_transfer_summarizer
        netssh = Netssh.new(Host.new('fake'))

        summarizer = netssh.send(:transfer_summarizer,'Transferring')

        [
         [1,    1000, :debug, 'Transferring afile 0.1%'],
         [1,    100,  :debug, 'Transferring afile 1.0%'],
         [99,   1000, :debug, 'Transferring afile 9.9%'],
         [15,   100,  :info,  'Transferring afile 15.0%'],
         [1,    3,    :info,  'Transferring afile 33.33%'],
         [0,    1,    :debug, 'Transferring afile 0.0%'],
         [1,    2,    :info,  'Transferring afile 50.0%'],
         [0,    0,    :warn,  'percentage 0/0'],
         [1023, 343,  :info,  'Transferring'],
        ].each do |transferred,total,method,substring|
          netssh.expects(method).with { |msg| msg.include?(substring) }
          summarizer.call(nil,'afile',transferred,total)
        end
      end

      def test_transfer_summarizer_uses_verbosity
        netssh = Netssh.new(Host.new('fake'))
        summarizer = netssh.send(:transfer_summarizer, 'Transferring', verbosity: :ERROR)
        netssh.expects(:error).with { |msg| msg.include?('Transferring afile 15.0%') }
        summarizer.call(nil,'afile',15,100)
      end

      if Net::SSH::Version::CURRENT >= Net::SSH::Version[3, 1, 0]
        def test_known_hosts_for_when_all_hosts_are_recognized
          perform_known_hosts_test('github', 'github.com')
        end

        def test_known_hosts_for_when_an_host_hash_is_recognized
          perform_known_hosts_test('github_hash', 'github.com')
        end

        def test_known_hosts_for_with_multiple_hosts
          perform_known_hosts_test('github', '192.30.252.123,github.com', 0)
          perform_known_hosts_test('github_ip', '192.30.252.123,github.com', 1)
        end
      end

      if defined?(::Net::SSH::HostKeyEntries::CertAuthority)
        def test_known_hosts_accepts_certificates_signed_by_a_matching_authority
          assert_marker_verification true, ['cert_authority'], 'host-cert.pub'
          assert_marker_verification true, ['cert_authority_hash'], 'host-cert.pub'
        end

        def test_known_hosts_does_not_trust_the_authority_as_a_server_key
          assert_marker_verification ::Net::SSH::HostKeyMismatch, ['cert_authority'], 'ca.pub'
          assert_marker_verification ::Net::SSH::HostKeyMismatch, ['cert_authority'], 'other.pub'
          assert_marker_verification ::Net::SSH::HostKeyMismatch, ['cert_authority'], 'host.pub'
        end

        def test_known_hosts_does_not_trust_an_unmatched_authority
          assert_marker_verification ::Net::SSH::HostKeyUnknown, ['cert_authority'], 'host-cert.pub', 'host.example.net'
        end

        def test_known_hosts_marker_matching_agrees_with_net_ssh
          options = known_hosts_options('cert_authority')
          ['host.example.com', 'host.example.com,192.0.2.1', '[host.example.com]:2222'].each do |host|
            expected = ::Net::SSH::KnownHosts.search_for(host, options)
            actual = Netssh::KnownHosts.new.search_for(host, options)
            assert_equal expected.map(&:class), actual.map(&:class)
          end
        end

        def test_known_hosts_caches_marker_lookups
          options = known_hosts_options('cert_authority')
          native = ::Net::SSH::KnownHosts.new(options[:user_known_hosts_file].first)
          entries = native.keys_for('host.example.com', options)
          native.expects(:keys_for).with('host.example.com', options).once.returns(entries)
          if native.respond_to?(:revoked_keys_for)
            revoked = native.revoked_keys_for('host.example.com')
            native.expects(:revoked_keys_for).with('host.example.com').once.returns(revoked)
          end
          ::Net::SSH::KnownHosts.expects(:new).with(options[:user_known_hosts_file].first).once.returns(native)
          reader = Netssh::KnownHosts.new
          2.times { assert_equal entries, reader.search_for('host.example.com', options).to_a }
        end

        def test_known_hosts_caches_check_host_ip_options_separately
          Tempfile.create('sshkit-markers') do |file|
            ca = File.read(known_hosts_fixture('cert_authority')).lines.last.split(' ', 3).last
            file.write("@cert-authority host.example.com,192.0.2.1 #{ca}")
            file.flush
            options = { user_known_hosts_file: [file.path], global_known_hosts_file: [] }
            reader = Netssh::KnownHosts.new
            host = 'host.example.com,192.0.2.2'
            assert_equal 1, reader.search_for(host, options).count
            assert_equal 0, reader.search_for(host, options.merge(check_host_ip: true)).count
            assert_equal 1, reader.search_for(host, options).count
          end
        end

        def test_known_hosts_add_invalidates_marker_cache
          Tempfile.create('sshkit-markers') do |file|
            file.write(File.read(known_hosts_fixture('cert_authority')))
            file.flush
            options = { user_known_hosts_file: [file.path], global_known_hosts_file: [] }
            reader = Netssh::KnownHosts.new
            assert_empty reader.search_for('host.example.net', options)
            key = known_hosts_key('host.pub')
            reader.add('host.example.net', key, options)
            assert_equal [key.to_blob], reader.search_for('host.example.net', options).map(&:to_blob)
          end
        end
      end

      if ::Net::SSH::HostKeys.method_defined?(:revoked?)
        def test_known_hosts_refuses_revoked_keys_even_if_trusted_in_another_file
          assert_marker_verification ::Net::SSH::HostKeyRevoked, ['revoked', 'trusted'], 'host.pub'
          assert_marker_verification ::Net::SSH::HostKeyRevoked, ['revoked_hash', 'trusted'], 'host.pub'
        end

        def test_known_hosts_refuses_revoked_keys_before_accept_new_can_add_them
          options = known_hosts_options('revoked')
          ::Net::SSH::KnownHosts.expects(:add).never
          [::Net::SSH::KnownHosts, Netssh::KnownHosts.new].each do |reader|
            keys = reader.search_for('host.example.com', options)
            assert_raises(::Net::SSH::HostKeyRevoked) do
              verify_known_hosts(keys, known_hosts_key('host.pub'), ::Net::SSH::Verifiers::AcceptNew.new)
            end
          end
        end

        def test_known_hosts_refuses_certificates_with_a_revoked_key_or_authority
          assert_marker_verification ::Net::SSH::HostKeyRevoked, ['cert_authority', 'revoked'], 'host-cert.pub'
          assert_marker_verification ::Net::SSH::HostKeyRevoked, ['cert_authority', 'revoked_ca'], 'host-cert.pub'
        end

        def test_known_hosts_does_not_apply_unmatched_revocations
          assert_marker_verification true, ['revoked_ca', 'trusted'], 'host.pub'
          assert_marker_verification ::Net::SSH::HostKeyUnknown, ['revoked'], 'host.pub', 'other.example.com'
        end
      end

      if defined?(::Net::SSH::HostKeyEntries::CertAuthority) &&
          ::Net::SSH::HostKeyEntries::CertAuthority.method_defined?(:matches_principal?)
        def test_known_hosts_retains_net_ssh_certificate_constraints
          ['expired-cert.pub', 'user-cert.pub', 'critical-cert.pub'].each do |certificate|
            assert_marker_verification ::Net::SSH::HostKeyMismatch, ['cert_authority'], certificate
          end
          assert_marker_verification ::Net::SSH::HostKeyMismatch, ['cert_authority'], 'host-cert.pub', 'other.example.com'
        end
      end

      private

      def known_hosts_fixture(name)
        File.expand_path("../../known_hosts/#{name}", File.dirname(__FILE__))
      end

      def known_hosts_options(*names)
        { user_known_hosts_file: [known_hosts_fixture(names.first)],
          global_known_hosts_file: names.drop(1).map { |name| known_hosts_fixture(name) } }
      end

      def known_hosts_key(name)
        blob = File.read(known_hosts_fixture(name)).split[1].unpack('m*').first
        ::Net::SSH::Buffer.new(blob).read_key
      end

      def verify_known_hosts(keys, key, verifier = ::Net::SSH::Verifiers::Always.new)
        session = Struct.new(:host_keys).new(keys)
        verifier.verify(session: session, key: key, fingerprint: 'test fingerprint')
      end

      def assert_marker_verification(expected, files, key_name, host = 'host.example.com')
        options = known_hosts_options(*files)
        [::Net::SSH::KnownHosts, Netssh::KnownHosts.new].each do |reader|
          keys = reader.search_for(host, options)
          key = known_hosts_key(key_name)
          if expected == true
            assert_equal true, verify_known_hosts(keys, key)
          else
            assert_raises(expected) { verify_known_hosts(keys, key) }
          end
        end
      end

      def perform_known_hosts_test(hostfile, hostlist, keys_count = 1)
        source = File.join(File.dirname(__FILE__), '../../known_hosts', hostfile)
        kh = Netssh::KnownHosts.new
        keys = kh.search_for(hostlist, user_known_hosts_file: source, global_known_hosts_file: Tempfile.new('sshkit-test').path)

        assert_instance_of ::Net::SSH::HostKeys, keys
        assert_equal(keys_count, keys.count)
        keys.each do |key|
          assert_equal("ssh-rsa", key.ssh_type)
        end
      end
    end
  end
end
