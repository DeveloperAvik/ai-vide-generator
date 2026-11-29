from app.schemas.content import Scene
from app.services import generation, lengthplan


def _sc(text):
    return Scene(scene_id="scene_000", type="instructor", narration=text, duration_seconds=10, on_screen_text="t", transition="fade", visual_description="v")


def test_echoed_sentence_is_dropped_from_the_later_scene():
    echo = "Having covered kerberos tgs abuse now bloodhound shows how attackers exploit service accounts."
    parts = {n: [] for n, _f, _g in lengthplan.SECTIONS}
    parts["technical"] = [_sc("First we map the graph edges in detail. " + echo)]
    parts["defense"] = [_sc("Monitor ldap enumeration on controllers. " + echo)]
    assert lengthplan.repetition_issues([x for p in parts.values() for x in p])
    generation._drop_echoed_sentences(parts)
    assert not lengthplan.repetition_issues([x for p in parts.values() for x in p])
    assert parts["technical"][0].narration.endswith(echo)  # earliest scene keeps it
    assert parts["defense"][0].narration == "Monitor ldap enumeration on controllers."


def test_single_sentence_scene_is_left_alone():
    echo = "Having covered kerberos tgs abuse now bloodhound shows how attackers exploit service accounts."
    parts = {n: [] for n, _f, _g in lengthplan.SECTIONS}
    parts["technical"] = [_sc(echo)]
    parts["defense"] = [_sc(echo)]
    generation._drop_echoed_sentences(parts)
    assert parts["defense"][0].narration == echo
