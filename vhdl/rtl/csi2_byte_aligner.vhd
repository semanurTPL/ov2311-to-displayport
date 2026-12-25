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
        SEARCH_WORDS : natural := 8      -- hs_active sonrasi kac kelime icinde sync aranir
    );
    port (
        clk        : in  std_logic;
        rst        : in  std_logic;
        hs_active  : in  std_logic;
        din        : in  std_logic_vector(7 downto 0);
        dout       : out std_logic_vector(7 downto 0) := (others => '0');
        dout_valid : out std_logic;
        sync_found : out std_logic;   -- darbe
        sync_error : out std_logic    -- darbe: pencere icinde sync bulunamadi
    );
end entity;

architecture rtl of csi2_byte_aligner is
    signal w, prev        : std_logic_vector(7 downto 0) := (others => '0');
    signal win            : std_logic_vector(15 downto 0);
    signal locked         : std_logic := '0';
    signal offs           : natural range 0 to 7 := 0;
    signal search_cnt     : natural range 0 to 15 := 0;
    signal searching_done : std_logic := '0';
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

    -- en dusuk kaymadan baslayarak 0xB8 ara
    process(win)
    begin
        hit <= '0'; hit_offs <= 0;
        for k in 7 downto 0 loop
            if win(k + 7 downto k) = x"B8" then hit <= '1'; hit_offs <= k; end if;
        end loop;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            prev       <= w;
            sync_found <= '0';
            sync_error <= '0';
            dout_valid <= '0';
            if rst = '1' or hs_active = '0' then
                locked         <= '0';
                search_cnt     <= 0;
                searching_done <= '0';
            elsif locked = '0' then
                if searching_done = '0' then
                    if hit = '1' then
                        locked     <= '1';
                        offs       <= hit_offs;
                        sync_found <= '1';
                    elsif search_cnt = SEARCH_WORDS - 1 then
                        searching_done <= '1';
                        sync_error     <= '1';
                    else
                        search_cnt <= search_cnt + 1;
                    end if;
                end if;
            else
                dout       <= win(offs + 7 downto offs);
                dout_valid <= '1';
            end if;
        end if;
    end process;
end architecture;
