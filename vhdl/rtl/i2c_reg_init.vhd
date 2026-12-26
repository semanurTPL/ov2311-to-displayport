-- -----------------------------------------------------------------------------
-- i2c_reg_init
-- Kucuk I2C ayar blogu (8 bit register adresli cipler icin). Kartta iki
-- SN65DPHY440 MIPI retimer ve DS100BR111 DP redriver bununla ayarlanir; hangi
-- cipe ne yazilacagi SEQ generic'inde verilir (ust bloklarda yazili).
--   start darbesi -> rst_n_out = 1 (cipin RSTN'ini birak) -> RST_WAIT_US bekle
--   -> SEQ listesini sirayla isle -> done.
-- SEQ: her islem 20 bit = x"K" & x"AA" & x"DD"
--   K = 0: AA register'ina DD yaz
--   K = 1: AA'yi oku, DD ile karsilastir (farkliysa id_error)
--   K = 2: AA'yi oku (karsilastirma yok)
--   K = 3: DD milisaniye bekle (ornegin saat cipinin PLL'inin kilitlenmesi icin)
--   K = F: liste sonu
--   Son okunan bayt rd_val'de gorunur.
-- Cip cevap vermezse ack_error = 1 olur ama blok durmaz, listeyi bitirip
-- done verir (kamera yolu beklemede kalmaz; hata UART durumunda gorunur).
-- Acik-drenaj: scl_low/sda_low = '1' iken hat 0'a cekilir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity i2c_reg_init is
    generic (
        CLK_HZ      : natural := 50_000_000;
        SCL_HZ      : natural := 100_000;
        DEV_ADDR    : std_logic_vector(6 downto 0);   -- 7 bit I2C adresi
        RST_WAIT_US : natural := 1000;                -- RSTN birakildiktan sonra bekleme
        SEQ         : std_logic_vector                -- islem listesi (20 bit x N), K = F ile biter
    );
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;
        start     : in  std_logic;     -- darbe
        rst_n_out : out std_logic;     -- '0' = cipin RSTN'ini asagi cek, '1' = birak
        scl_low   : out std_logic;
        sda_low   : out std_logic;
        sda_in    : in  std_logic;
        busy      : out std_logic;
        done      : out std_logic;
        ack_error : out std_logic;     -- yapiskan: cip I2C'de cevap vermedi
        id_error  : out std_logic;     -- yapiskan: K = 1 karsilastirmasi tutmadi
        rd_val    : out std_logic_vector(7 downto 0)   -- son okunan bayt
    );
end entity;

architecture rtl of i2c_reg_init is
    constant QDIV : natural := CLK_HZ / (SCL_HZ * 4);
    constant US   : natural := CLK_HZ / 1_000_000;

    constant S : std_logic_vector(SEQ'length - 1 downto 0) := SEQ;
    constant N : natural := SEQ'length / 20;
    type ent_t is record k : std_logic_vector(3 downto 0); a, d : std_logic_vector(7 downto 0); end record;
    type list_t is array (0 to N - 1) of ent_t;
    function mk return list_t is
        variable l : list_t;
        variable b : natural;
    begin
        for i in 0 to N - 1 loop
            b := S'length - 20 * i;
            l(i) := (S(b - 1 downto b - 4), S(b - 5 downto b - 12), S(b - 13 downto b - 20));
        end loop;
        return l;
    end function;
    constant LIST : list_t := mk;

    type st_t is (S_IDLE, S_WAIT, S_DLY, S_FETCH, S_OP, S_START, S_TX, S_RX, S_STOP, S_DONE);
    signal st      : st_t := S_IDLE;
    signal idx     : natural range 0 to N - 1 := 0;
    signal e       : ent_t;
    signal step    : natural range 0 to 15 := 0;
    signal tmr     : natural range 0 to QDIV := 0;
    signal waitcnt : natural := 0;
    signal q       : natural range 0 to 3 := 0;
    signal bitn    : natural range 0 to 8 := 0;
    signal sh, rx  : std_logic_vector(7 downto 0) := (others => '0');
    signal op      : natural range 0 to 4;     -- 0 START, 1 TX, 2 RX(NACK), 3 STOP, 4 islem sonu
    signal op_byte : std_logic_vector(7 downto 0);
    signal tick    : std_logic;
    signal scl_l, sda_l : std_logic := '0';
begin
    e       <= LIST(idx);
    tick    <= '1' when tmr = QDIV - 1 else '0';
    scl_low <= scl_l; sda_low <= sda_l;

    -- islem mikro-kodu (8 bit register adresi)
    process(e, step)
    begin
        op_byte <= x"00";
        if e.k = x"0" then
            case step is
                when 0 => op <= 0;
                when 1 => op <= 1; op_byte <= DEV_ADDR & '0';
                when 2 => op <= 1; op_byte <= e.a;
                when 3 => op <= 1; op_byte <= e.d;
                when 4 => op <= 3;
                when others => op <= 4;
            end case;
        else
            case step is
                when 0 => op <= 0;
                when 1 => op <= 1; op_byte <= DEV_ADDR & '0';
                when 2 => op <= 1; op_byte <= e.a;
                when 3 => op <= 3;
                when 4 => op <= 0;
                when 5 => op <= 1; op_byte <= DEV_ADDR & '1';
                when 6 => op <= 2;
                when 7 => op <= 3;
                when others => op <= 4;
            end case;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                st <= S_IDLE; tmr <= 0; q <= 0; idx <= 0; step <= 0;
                scl_l <= '0'; sda_l <= '0'; rst_n_out <= '0';
                busy <= '0'; done <= '0'; ack_error <= '0'; id_error <= '0'; rd_val <= (others => '0');
            else
                if tick = '1' then tmr <= 0; else tmr <= tmr + 1; end if;
                case st is
                    when S_IDLE =>
                        if start = '1' then
                            busy <= '1'; done <= '0'; idx <= 0;
                            rst_n_out <= '1'; waitcnt <= RST_WAIT_US * US; st <= S_WAIT;
                        end if;
                    when S_WAIT =>       -- RSTN birakildi, hat serbest (retimer strap orneklemesi)
                        if waitcnt = 0 then st <= S_FETCH; else waitcnt <= waitcnt - 1; end if;
                    when S_FETCH =>
                        step <= 0;
                        if e.k = x"F" then st <= S_DONE;
                        elsif e.k = x"3" then waitcnt <= to_integer(unsigned(e.d)) * 1000 * US; st <= S_DLY;
                        else st <= S_OP; end if;
                    when S_DLY =>
                        if waitcnt = 0 then idx <= idx + 1; st <= S_FETCH; else waitcnt <= waitcnt - 1; end if;
                    when S_OP =>
                        q <= 0; tmr <= 0; bitn <= 0; sh <= op_byte;
                        case op is
                            when 0 => st <= S_START;
                            when 1 => st <= S_TX;
                            when 2 => st <= S_RX;
                            when 3 => st <= S_STOP;
                            when others =>
                                if e.k = x"1" and rx /= e.d then id_error <= '1'; end if;
                                if e.k /= x"0" then rd_val <= rx; end if;
                                idx <= idx + 1; st <= S_FETCH;
                        end case;
                    when S_START =>
                        if tick = '1' then
                            case q is
                                when 0 => sda_l <= '0';
                                when 1 => scl_l <= '0';
                                when 2 => sda_l <= '1';
                                when 3 => scl_l <= '1'; step <= step + 1; st <= S_OP;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    when S_TX =>
                        if tick = '1' then
                            case q is
                                when 0 => if bitn = 8 then sda_l <= '0'; else sda_l <= not sh(7); end if;
                                when 1 => scl_l <= '0';
                                when 2 => if bitn = 8 and sda_in = '1' then ack_error <= '1'; end if;
                                when 3 =>
                                    scl_l <= '1';
                                    if bitn = 8 then step <= step + 1; st <= S_OP;
                                    else bitn <= bitn + 1; sh <= sh(6 downto 0) & '0'; end if;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    when S_RX =>
                        if tick = '1' then
                            case q is
                                when 0 => sda_l <= '0';
                                when 1 => scl_l <= '0';
                                when 2 => if bitn /= 8 then rx <= rx(6 downto 0) & sda_in; end if;
                                when 3 =>
                                    scl_l <= '1';
                                    if bitn = 8 then step <= step + 1; st <= S_OP; else bitn <= bitn + 1; end if;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    when S_STOP =>
                        if tick = '1' then
                            case q is
                                when 0 => sda_l <= '1';
                                when 1 => scl_l <= '0';
                                when 2 => sda_l <= '0';
                                when 3 => step <= step + 1; st <= S_OP;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    when S_DONE =>
                        busy <= '0'; done <= '1';
                end case;
            end if;
        end if;
    end process;
end architecture;
