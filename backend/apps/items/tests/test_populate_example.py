import pytest
from django.contrib.auth import get_user_model
from django.core.management import call_command
from django.core.management.base import CommandError

from apps.vaults.models import VaultMembership

User = get_user_model()


@pytest.mark.django_db
@pytest.mark.parametrize("prompt_demo_password", [False, True])
def test_populate_example_gives_demo_viewer_and_admin_admin(
    site_admin_user, monkeypatch, prompt_demo_password
):
    module = "apps.items.management.commands.populate_example"
    password = "A-private-example-passphrase" if prompt_demo_password else "DEMOdemo123!"
    monkeypatch.setattr(f"{module}.sys.stdin.isatty", lambda: True)
    monkeypatch.setattr(f"{module}.getpass", lambda _: password)
    call_command("populate_example", verbosity=0, prompt_demo_password=prompt_demo_password)

    demo = User.objects.get(username="demo")
    assert not demo.is_site_admin
    assert demo.check_password(password)
    demo_memberships = VaultMembership.objects.filter(user=demo)
    assert demo_memberships.count() == 6
    assert set(demo_memberships.values_list("role", flat=True)) == {"viewer"}

    admin_roles = VaultMembership.objects.filter(
        user=site_admin_user, vault__in=demo_memberships.values("vault")
    ).values_list("role", flat=True)
    assert list(admin_roles) == ["admin"] * 6


@pytest.mark.django_db
def test_populate_example_rejects_mismatched_password_before_replacing_demo(
    site_admin_user, monkeypatch
):
    demo = User.objects.create_user(username="demo", email="demo@example.com")
    module = "apps.items.management.commands.populate_example"
    passwords = iter(["A-private-example-passphrase", "A-different-example-passphrase"])
    monkeypatch.setattr(f"{module}.sys.stdin.isatty", lambda: True)
    monkeypatch.setattr(f"{module}.getpass", lambda _: next(passwords))

    with pytest.raises(CommandError, match="do not match"):
        call_command("populate_example", prompt_demo_password=True)

    assert User.objects.get(username="demo").pk == demo.pk


@pytest.mark.django_db
def test_populate_example_requires_site_admin():
    with pytest.raises(SystemExit):
        call_command("populate_example", verbosity=0)
    assert not User.objects.filter(username="demo").exists()
