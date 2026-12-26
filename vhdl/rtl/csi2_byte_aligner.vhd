-- -----------------------------------------------------------------------------
-- csi2_byte_aligner
-- PF_IOD_GENERIC_RX'ten gelen hizasiz 8 bitlik kelimelerde D-PHY sync baytini
-- (0xB8; hatta zaman sirasiyla 0,0,0,1,1,1,0,1) arar, bulunan bit kaymasini
-- paket sonuna kadar kilitler ve hizali bayt uretir.
-- Varsayim: din(0) zamanca ilk gelen bit. Degilse BIT_REVERSE = true.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_byte_aligner is
    generic (
        BIT_REVERSE  : boolean := false;
        SETTLE_WORDS : natural := 5      -- hs_active sonrasi yok sayilan kelime (D-PHY THS-SETTLE).
                                         -- Ust sinir yok: sync, hat LP-11'e donene kadar aranir
    );
    port (
        clk        : in  std_logic;
        rst        : in  std_logic;
        hs_active  : in  std_logic;
        din        : in  std_logic_vector(7 downto 0);
        dout       : out std_logic_vector(7 downto 0) := (others => '0');
        dout_valid : out std_logic;
        sync_found : out std_logic;   -- darbe
        sync_error : out std_logic    -- darbe: hat LP-11'e dondu ama sync bulunamadi
    );
end entity;

architecture rtl of csi2_byte_aligner is
    signal w, prev, prev2 : std_logic_vector(7 downto 0) := (others => '0');
    signal win            : std_logic_vector(15 downto 0);
    signal locked         : std_logic := '0';
    signal offs           : natural range 0 to 7 := 0;
    signal settle_cnt     : natural range 0 to SETTLE_WORDS := 0;
    signal hs_d           : std_logic := '0';
    signal hit            : std_logic;
    signal hit_offs       : natural range 0 to 7;
begin
    gen_rev : if BIT_REVERSE generate
        g : for i in 0 to 7 generate w(i) <= din(7 - i); end generate;
    end generate;
    gen_norm : if not BIT_REVERSE generate
        w <= din;
    end generate;

    win <= w & prev;          -- prev daha eski: alt bitler once geldi

    -- 0xB8 ara; hemen oncesindeki 8 bit de 0 olmali (HS-zero), rastgele eslesme elenir
    process(win, prev2)
        variable h : std_logic_vector(23 downto 0);
    begin
        h := win & prev2;
        hit <= '0'; hit_offs <= 0;
        for k in 7 downto 0 loop
            if h(k + 15 downto k) = x"B800" then hit <= '1'; hit_offs <= k; end if;
        end loop;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            prev       <= w;
            prev2      <= prev;
            hs_d       <= hs_active;
            sync_found <= '0';
            sync_error <= '0';
            dout_valid <= '0';
            if rst = '1' or hs_active = '0' then
                locked     <= '0';
                settle_cnt <= 0;
                if rst = '0' and hs_d = '1' and locked = '0' then sync_error <= '1'; end if;
            elsif locked = '0' then
                if settle_cnt /= SETTLE_WORDS then
                    settle_cnt <= settle_cnt + 1;
                elsif hit = '1' then
                    locked     <= '1';
                    offs       <= hit_offs;
                    sync_found <= '1';
                end if;
            else
                dout       <= win(offs + 7 downto offs);
                dout_valid <= '1';
            end if;
        end if;
    end process;
end architecture;
