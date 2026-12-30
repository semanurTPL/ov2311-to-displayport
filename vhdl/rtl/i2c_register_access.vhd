-- -----------------------------------------------------------------------------
-- i2c_register_access
-- Cip suruculeri ile i2c_master arasindaki ara blok. Surucu "su register'a su
-- degeri yaz" ya da "su register'i oku" der; bu blok bunu i2c_master'in
-- komut / yazma akisi / okuma akisi arayuzune cevirir.
--
--   Yazma: cmd_wr_len = register adresi baytlari + 1, cmd_rd_len = 0
--          S  adres+W  [reg yuksek]  reg dusuk  veri  P
--   Okuma: cmd_wr_len = register adresi baytlari,     cmd_rd_len = 1
--          S  adres+W  [reg yuksek]  reg dusuk  Sr  adres+R  veri(NACK)  P
--
-- Surucu tarafi: request_ready = 1 iken request_valid'e 1 saatlik darbe.
-- Islem bitince request_done 1 saat 1 olur; request_status i2c_master'in
-- durum kodudur: "00" tamam, "01" cevap yok (NACK), "10" zaman asimi,
-- "11" hat kilitli (SCL/SDA asagida tutuluyor). Okuma basarisizsa read_value = 0xFF.
--
-- Akis (FSM): ACCESS_IDLE -> ACCESS_SEND_COMMAND -> ACCESS_TRANSFER -> ACCESS_IDLE
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity i2c_register_access is
    port (
        clk                        : in  std_logic;
        reset                      : in  std_logic;
        -- surucu tarafi
        request_valid              : in  std_logic;
        request_ready              : out std_logic;
        request_read               : in  std_logic;                       -- 1 = oku, 0 = yaz
        device_address             : in  std_logic_vector(6 downto 0);
        register_address           : in  std_logic_vector(15 downto 0);
        register_address_two_bytes : in  std_logic;                       -- 1 = 16 bit adres (OV2311)
        write_value                : in  std_logic_vector(7 downto 0);
        request_done               : out std_logic;
        read_value                 : out std_logic_vector(7 downto 0);
        request_status             : out std_logic_vector(1 downto 0);
        -- i2c_master tarafi (i2c_master port adlariyla ayni)
        cmd_valid                  : out std_logic;
        cmd_ready                  : in  std_logic;
        cmd_addr                   : out std_logic_vector(9 downto 0);
        cmd_ten                    : out std_logic;
        cmd_wr_len                 : out std_logic_vector(7 downto 0);
        cmd_rd_len                 : out std_logic_vector(7 downto 0);
        wd_valid                   : out std_logic;
        wd_ready                   : in  std_logic;
        wd_data                    : out std_logic_vector(7 downto 0);
        rd_valid                   : in  std_logic;
        rd_ready                   : out std_logic;
        rd_data                    : in  std_logic_vector(7 downto 0);
        done                       : in  std_logic;
        status                     : in  std_logic_vector(1 downto 0)
    );
end entity;

architecture rtl of i2c_register_access is
    type access_state_type is (ACCESS_IDLE, ACCESS_SEND_COMMAND, ACCESS_TRANSFER);
    signal access_state : access_state_type := ACCESS_IDLE;

    -- gonderilecek baytlar: [reg yuksek] reg dusuk [veri]
    type byte_array_type is array (0 to 2) of std_logic_vector(7 downto 0);
    signal bytes_to_write     : byte_array_type := (others => (others => '0'));
    signal write_byte_count   : natural range 0 to 3 := 0;
    signal write_byte_index   : natural range 0 to 3 := 0;
    signal read_byte_count    : natural range 0 to 1 := 0;

    signal command_valid_register : std_logic := '0';
    signal device_address_register : std_logic_vector(6 downto 0) := (others => '0');
    signal read_value_register    : std_logic_vector(7 downto 0) := (others => '0');
    signal status_register        : std_logic_vector(1 downto 0) := "00";
    signal done_register          : std_logic := '0';
begin
    request_ready  <= '1' when access_state = ACCESS_IDLE else '0';
    request_done   <= done_register;
    read_value     <= read_value_register;
    request_status <= status_register;

    cmd_valid  <= command_valid_register;
    cmd_addr   <= "000" & device_address_register;   -- 7 bit adres
    cmd_ten    <= '0';
    cmd_wr_len <= std_logic_vector(to_unsigned(write_byte_count, 8));
    cmd_rd_len <= std_logic_vector(to_unsigned(read_byte_count, 8));
    -- yazma akisi: sira gelen bayt hep hazir bekler
    wd_valid   <= '1' when access_state = ACCESS_TRANSFER and write_byte_index < write_byte_count else '0';
    wd_data    <= bytes_to_write(write_byte_index) when write_byte_index < 3 else x"00";
    rd_ready   <= '1';                                -- okunan bayt hemen alinir

    process(clk)
    begin
        if rising_edge(clk) then
            done_register <= '0';
            if reset = '1' then
                access_state           <= ACCESS_IDLE;
                command_valid_register <= '0';
                write_byte_index       <= 0;
                status_register        <= "00";
                read_value_register    <= (others => '0');
            else
                case access_state is
                    when ACCESS_IDLE =>
                        if request_valid = '1' then
                            device_address_register <= device_address;
                            if register_address_two_bytes = '1' then
                                bytes_to_write(0) <= register_address(15 downto 8);
                                bytes_to_write(1) <= register_address(7 downto 0);
                                bytes_to_write(2) <= write_value;
                                if request_read = '1' then write_byte_count <= 2; else write_byte_count <= 3; end if;
                            else
                                bytes_to_write(0) <= register_address(7 downto 0);
                                bytes_to_write(1) <= write_value;
                                bytes_to_write(2) <= x"00";
                                if request_read = '1' then write_byte_count <= 1; else write_byte_count <= 2; end if;
                            end if;
                            if request_read = '1' then read_byte_count <= 1; else read_byte_count <= 0; end if;
                            if request_read = '1' then
                                read_value_register <= x"FF";   -- cip cevap vermezse FF kalir (bos hat gibi)
                            end if;
                            write_byte_index       <= 0;
                            command_valid_register <= '1';
                            access_state           <= ACCESS_SEND_COMMAND;
                        end if;

                    when ACCESS_SEND_COMMAND =>       -- i2c_master komutu alana kadar bekle
                        if cmd_ready = '1' then
                            command_valid_register <= '0';
                            access_state           <= ACCESS_TRANSFER;
                        end if;

                    when ACCESS_TRANSFER =>           -- baytlari ver, okunani al, done'i bekle
                        if write_byte_index < write_byte_count and wd_ready = '1' then
                            write_byte_index <= write_byte_index + 1;
                        end if;
                        if rd_valid = '1' then
                            read_value_register <= rd_data;
                        end if;
                        if done = '1' then
                            status_register <= status;
                            done_register   <= '1';
                            access_state    <= ACCESS_IDLE;
                        end if;
                end case;
            end if;
        end if;
    end process;
end architecture;
