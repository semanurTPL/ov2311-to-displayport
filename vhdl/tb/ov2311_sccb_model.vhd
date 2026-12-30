-- -----------------------------------------------------------------------------
-- ov2311_sccb_model (yalniz benzetim)
-- OV2311 sensorunun I2C/SCCB tarafinin modeli: 16 bit register adresi, okuma
-- (tekrarli START ile ya da STOP + START ile), otomatik adres artisi.
--   shutdown_n = 0 iken cevap vermez ve register'lar silinir.
--   0x300A / 0x300B okununca 0x23 / 0x11 dondurur.
--   Her yazmayi ov2311_init_rom listesiyle (siradaki tip-0 satiri) karsilastirir.
--   0x0100 = 1 yazilinca streaming = 1.
-- Hat: sda '0' ya da 'Z' surulur (tb'de 'H' pull-up olmali).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity ov2311_sccb_model is
    generic (
        DEVICE_ADDRESS : std_logic_vector(6 downto 0) := "1100000";
        TEST_PATTERN   : boolean := false
    );
    port (
        scl            : in    std_logic;
        sda            : inout std_logic;
        shutdown_n     : in    std_logic;
        write_count    : out   natural;    -- toplam yazma
        mismatch_count : out   natural;    -- listeyle uyusmayan yazma
        streaming      : out   std_logic
    );
end entity;

architecture sim of ov2311_sccb_model is
    signal pull_sda_low   : std_logic := '0';
    signal expected_index : unsigned(7 downto 0) := (others => '0');
    signal expected_word  : std_logic_vector(25 downto 0);
begin
    sda <= '0' when pull_sda_low = '1' else 'Z';
    expected_list : entity work.ov2311_init_rom port map (entry_index => expected_index, entry_word => expected_word);

    process
        variable in_transfer, read_direction, address_match : boolean := false;
        variable bit_count, byte_count : natural := 0;
        variable shift_register : std_logic_vector(7 downto 0) := (others => '0');
        variable register_pointer : unsigned(15 downto 0) := (others => '0');
        variable writes, mismatches : natural := 0;
        variable expected_data : std_logic_vector(7 downto 0);

        impure function read_register(address : unsigned(15 downto 0)) return std_logic_vector is
        begin
            if address = x"300A" then return x"23";
            elsif address = x"300B" then return x"11";
            else return x"00";
            end if;
        end function;

        -- listede siradaki yazma satirina ilerle (bekleme / okuma satirlarini atla)
        procedure skip_to_next_write is
        begin
            for guard in 0 to 255 loop
                wait for 1 ps;                       -- ROM ciktisi yeni adrese gelsin
                exit when expected_word(25 downto 24) = "00" or expected_word(25 downto 24) = "11";
                expected_index <= expected_index + 1;
            end loop;
        end procedure;
    begin
        write_count    <= 0;
        mismatch_count <= 0;
        streaming      <= '0';
        expected_index <= (others => '0');
        wait for 1 ns;
        skip_to_next_write;
        loop
            wait on scl, sda, shutdown_n;
            if to_x01(shutdown_n) /= '1' then
                in_transfer := false;
                pull_sda_low <= '0';
                streaming <= '0';
                if shutdown_n'event then                -- yeniden acilista liste bastan beklenir
                    expected_index <= (others => '0');
                    skip_to_next_write;
                end if;
            elsif sda'event and to_x01(sda) = '0' and to_x01(scl) = '1' then        -- START / tekrarli START
                in_transfer := true; bit_count := 0; byte_count := 0;
            elsif sda'event and to_x01(sda) = '1' and to_x01(scl) = '1' then        -- STOP
                in_transfer := false;
            elsif scl'event and to_x01(scl) = '1' and in_transfer then
                if bit_count < 8 and not (byte_count > 0 and read_direction) then
                    shift_register := shift_register(6 downto 0) & to_x01(sda);
                end if;
                bit_count := bit_count + 1;
            elsif scl'event and to_x01(scl) = '0' and in_transfer then
                if bit_count = 8 then
                    if byte_count = 0 then
                        read_direction := shift_register(0) = '1';
                        address_match  := shift_register(7 downto 1) = DEVICE_ADDRESS;
                    elsif not read_direction and address_match then
                        if byte_count = 1 then
                            register_pointer(15 downto 8) := unsigned(shift_register);
                        elsif byte_count = 2 then
                            register_pointer(7 downto 0) := unsigned(shift_register);
                        else
                            writes := writes + 1;
                            write_count <= writes;
                            expected_data := expected_word(7 downto 0);
                            if TEST_PATTERN and expected_word(23 downto 8) = x"5E00" then
                                expected_data := x"80";
                            end if;
                            if expected_word(25 downto 24) /= "00" or
                               std_logic_vector(register_pointer) /= expected_word(23 downto 8) or
                               shift_register /= expected_data then
                                mismatches := mismatches + 1;
                                mismatch_count <= mismatches;
                            end if;
                            if register_pointer = x"0100" then
                                streaming <= shift_register(0);
                            end if;
                            register_pointer := register_pointer + 1;
                            expected_index <= expected_index + 1;
                            skip_to_next_write;
                        end if;
                    end if;
                    byte_count := byte_count + 1;
                    if address_match and not (read_direction and byte_count > 1) then
                        pull_sda_low <= '1' after 300 ns;     -- ACK
                    else
                        pull_sda_low <= '0' after 300 ns;
                    end if;
                elsif bit_count = 9 then
                    bit_count := 0;
                    if read_direction and byte_count = 1 and address_match then
                        shift_register := read_register(register_pointer);
                        pull_sda_low <= not shift_register(7) after 300 ns;   -- okumanin ilk biti
                    else
                        pull_sda_low <= '0' after 300 ns;
                    end if;
                elsif read_direction and byte_count >= 1 and bit_count < 8 and address_match then
                    pull_sda_low <= not shift_register(7 - bit_count) after 300 ns;
                end if;
            end if;
        end loop;
    end process;
end architecture;
