defmodule Portal.Repo.Migrations.AddNccOtpSide do
  @moduledoc """
  `ncc_otp_side(release, major, floors)`: which side of its major's OTP
  compiler floor a release is on, as `Portal.Precompiled.OtpFloors.side/2`
  places it (OTP's version tree, `versions:compare/2`): `before`, `with`,
  `unknown` or `none`. The published-files SQL selects an earlier build by
  the same `{lock, side}` slot the manifest lists it by (re-review L-c).
  `floors` is the `OtpFloors.floors/0` map as JSON, which the caller passes,
  so a floor added there needs no new migration.
  `Portal.Precompiled.OtpSideSqlTest` holds the two to one answer.
  """

  use Ecto.Migration

  def up do
    execute("""
    CREATE OR REPLACE FUNCTION ncc_otp_side(release text, major text, floors jsonb)
    RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS $fn$
    DECLARE
      floor text;
      a int[];
      b int[];
      an boolean;
      bn boolean;
      la int;
      lb int;
      i int := 1;
    BEGIN
      IF major IS NULL OR major !~ '^[0-9]{1,4}$' THEN
        RETURN 'unknown';
      END IF;
      floor := floors ->> major;
      IF floor IS NULL THEN
        RETURN 'none';
      END IF;
      IF release IS NULL OR release !~ '^[0-9]{1,4}(\\.[0-9]{1,6}){1,5}$'
         OR split_part(release, '.', 1) <> major THEN
        RETURN 'unknown';
      END IF;
      a := string_to_array(release, '.')::int[];
      b := string_to_array(floor, '.')::int[];
      an := cardinality(a) <= 3;
      bn := cardinality(b) <= 3;
      WHILE cardinality(a) < 3 LOOP a := a || 0; END LOOP;
      WHILE cardinality(b) < 3 LOOP b := b || 0; END LOOP;
      la := cardinality(a);
      lb := cardinality(b);
      LOOP
        IF i > la AND i > lb THEN
          RETURN 'with';
        ELSIF i > la THEN
          RETURN 'before';
        ELSIF i > lb THEN
          RETURN 'with';
        ELSIF a[i] < b[i] THEN
          RETURN CASE WHEN an OR i = la THEN 'before' ELSE 'unknown' END;
        ELSIF a[i] > b[i] THEN
          RETURN CASE WHEN bn OR i = lb THEN 'with' ELSE 'unknown' END;
        END IF;
        i := i + 1;
      END LOOP;
    END
    $fn$
    """)
  end

  def down do
    execute("DROP FUNCTION IF EXISTS ncc_otp_side(text, text, jsonb)")
  end
end
